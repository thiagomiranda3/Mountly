import CryptoKit
import Foundation
import Synchronization

/// One short-lived connection for an explicit operation. A review, a
/// confirmation and a history query never share or hold an idle handle.
/// Respect the existing per-host, global and bandwidth limits. If a
/// separate connection isn't available, serialize on the volume as usual.
final class DAVRenameTransport: Sendable {
  private final class Lane: @unchecked Sendable {
    let permit: AuxiliaryRead
    let queue = DispatchQueue(label: "Mountly.DAVRename", qos: .utility)
    let remote: Remote
    init(_ source: Remote, permit: AuxiliaryRead) {
      self.permit = permit
      remote = Remote(source.account, health: source.health)
      #if DEBUG
        remote.onWriteStage = source.onWriteStage
      #endif
    }
  }

  private let owner: Storage
  private let session: Storage.Session
  private let lane: Lane?

  #if DEBUG
    var independent: Bool { lane != nil }
  #endif

  init(owner: Storage, session: Storage.Session, from source: Remote, permit: AuxiliaryRead?) {
    self.owner = owner
    self.session = session
    lane = permit.map { Lane(source, permit: $0) }
  }

  private func run<Value: Sendable>(
    _ operation: @escaping @Sendable (Remote, () throws -> Void) throws -> Value
  ) async throws -> Value {
    try Task.checkCancellation()
    try owner.checkSession(session)
    let cancelled = Mutex(false)
    let work: @Sendable (Remote) throws -> Value = { [self] remote in
      func check() throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
        try owner.checkSession(session)
      }
      try check()
      let prior = remote.readSession
      remote.readSession = Storage.ReadSession(owner: owner, generation: session.generation)
      defer { remote.readSession = prior }
      let result = try operation(remote, check)
      try check()
      return result
    }
    return try await withTaskCancellationHandler {
      guard let lane else { return try await owner.onRenameQueue(work) }
      return try await withTaskExecutorPreference(lane.queue) {
        try owner.countAuxiliary(lane.remote, showingActivity: true) {
          Result { try work(lane.remote) }
        }.get()
      }
    } onCancel: {
      cancelled.withLock { $0 = true }
    }
  }

  func listing(_ path: String) async throws -> [Entry] {
    try DAVRenameFolder.requirePath(path)
    return try await run { remote, check in
      try Self.list(path, on: remote, check: check)
    }
  }

  private static func list(_ path: String, on remote: Remote, check: () throws -> Void) throws
    -> [Entry]
  {
    var prefix = ""
    for part in path.remoteParts {
      let key = DAVRenameFolder.key(part)
      let entries = try remote.list(prefix)
      try check()
      let matches = entries.lazy.filter { DAVRenameFolder.key($0.name) == key }.prefix(2)
      guard matches.count == 1, let directory = matches.first, directory.directory,
        directory.name.utf8.elementsEqual(part.utf8)
      else { throw DAVRenameFolder.changed }
      prefix = prefix.appendingRemote(part)
    }
    return try remote.list(prefix)
  }

  func digest(_ path: String, entry: Entry, retaining: DigestCopy? = nil) async throws -> Data {
    guard DAVRenameFolder.eligible(entry),
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true
    else {
      throw DAVRenameFolder.unavailable
    }
    return try await run { remote, check in
      if entry.size > 0 {
        return try remote.digest(path, entry: entry, retaining: retaining, check: check)
      }
      // A zero-length range normally makes no request. Require a
      // conditional GET with the exact validator and a bounded empty body.
      try remote.call(
        remote.p.url(path), headers: ["If-Match: " + entry.etag],
        version: entry.etag, davExpected: .empty)
      return Data(SHA256.hash(data: Data()))
    }
  }

  func move(
    _ pair: DAVRenameFolder.Pair, in folder: String,
    prepare: @escaping @Sendable () throws -> Void
  ) async throws {
    guard owner.profile.allowsDAVRenames, DAVRenameFolder.eligible(pair.from),
      DAVRenameFolder.allowed(pair.to)
    else { throw DAVRenameFolder.unavailable }
    try DAVRenameFolder.requirePath(folder)
    let source = pair.source(in: folder)
    let destination = try owner.profile.url(pair.destination(in: folder))
    let headers = ["Destination: " + destination, "Overwrite: F", "If-Match: " + pair.from.etag]
    try await run { [owner] remote, check in
      let lock = try remote.davLock(source, matching: pair.from)
      try lock.requireWritable()
      guard lock == .clear else { throw DAVRenameFolder.unavailable }
      try check()
      let entries = try Self.list(folder, on: remote, check: check)
      try DAVRenameFolder.validate([pair], against: entries, in: folder, profile: remote.p)
      let url = try remote.p.url(source)
      try check()
      try prepare()
      try check()
      // libcurl may replay a request on an expired reused connection.
      // Use a new socket for MOVE without consuming another connection.
      remote.readSession = nil
      remote.disconnect()
      defer { owner.refresh() }
      try check()
      try remote.call(url, method: "MOVE", headers: headers, davExpected: .created)
      #if DEBUG
        remote.onWriteStage?("davRenameMoved")
      #endif
    }
  }
}
