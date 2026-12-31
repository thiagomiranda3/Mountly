import Foundation

/// One short-lived connection for an explicit operation. A review, a
/// confirmation and a history query never share or hold an idle handle.
/// Respect the existing per-host, global and bandwidth limits. If a
/// separate connection isn't available, serialize on the volume as usual.
final class BatchNameTransport: Sendable {
  private final class Lane: @unchecked Sendable {
    let permit: AuxiliaryRead
    let queue = DispatchQueue(label: "Mountly.BatchNames", qos: .utility)
    let remote: Remote
    init(_ source: Remote, permit: AuxiliaryRead) {
      self.permit = permit
      remote = Remote(source.account, health: source.health)
      #if DEBUG
        remote.onWriteStage = source.onWriteStage
        remote.beforePublish = source.beforePublish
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
    // A flag checked between callbacks cannot stop a peer that sends
    // nothing. Wake only this operation's read, including on the shared
    // queue. Mutations detach the session before going on the wire.
    let control = DownloadControl()
    let work: @Sendable (Remote) throws -> Value = { [self] remote in
      func check() throws {
        try control.checkCancelled()
        try owner.checkSession(session)
      }
      try check()
      let prior = remote.readSession
      remote.readSession = Storage.ReadSession(
        owner: owner, generation: session.generation, control: control)
      defer { remote.readSession = prior }
      let result = try operation(remote, check)
      try check()
      return result
    }
    return try await withTaskCancellationHandler {
      guard let lane else { return try await owner.onBatchNameQueue(work) }
      return try await withTaskExecutorPreference(lane.queue) {
        try owner.countAuxiliary(lane.remote, showingActivity: true) {
          Result { try work(lane.remote) }
        }.get()
      }
    } onCancel: {
      control.cancel()
    }
  }

  func listing(_ path: String) async throws -> [Entry] {
    try BatchNameFolder.requirePath(path)
    return try await run { remote, check in
      try Self.list(path, on: remote, check: check)
    }
  }

  private static func list(_ path: String, on remote: Remote, check: () throws -> Void) throws
    -> [Entry]
  {
    var prefix = ""
    for part in path.remoteParts {
      let key = BatchNameFolder.key(part)
      let entries = try remote.list(prefix)
      try check()
      let matches = entries.lazy.filter { BatchNameFolder.key($0.name) == key }.prefix(2)
      guard matches.count == 1, let directory = matches.first, directory.directory,
        directory.name.utf8.elementsEqual(part.utf8)
      else { throw BatchNameFolder.changed }
      prefix = prefix.appendingRemote(part)
    }
    return try remote.list(prefix)
  }

  func digest(_ path: String, entry: Entry, retaining: DigestCopy? = nil) async throws -> Data {
    guard BatchNameFolder.eligible(entry),
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true
    else {
      throw BatchNameFolder.unavailable
    }
    return try await run { remote, check in
      if remote.p.kind == .s3 {
        guard retaining == nil else { throw BatchNameFolder.unavailable }
        return try remote.batchS3Digest(path, entry, check: check)
      }
      return try remote.digestDAVFile(path, entry: entry, retaining: retaining, check: check)
    }
  }

  /// Never route an S3 operation through the WebDAV mutation path.
  /// The reviewed source must still match just before reserving the row.
  func duplicate(
    _ pair: BatchNameFolder.Pair, in folder: String, expected: Data,
    prepare: @escaping @Sendable () throws -> Void
  ) async throws {
    guard owner.profile.batchNameOperation == .duplicateS3, expected.count == 32,
      BatchNameFolder.eligible(pair.from), BatchNameFolder.canDuplicate(pair.from),
      BatchNameFolder.allowed(pair.to)
    else { throw BatchNameFolder.unavailable }
    try BatchNameFolder.requirePath(folder)
    let source = pair.source(in: folder)
    let destination = pair.destination(in: folder)
    try await run { [owner] remote, check in
      guard let session = remote.readSession,
        try remote.batchS3Digest(source, pair.from, check: check) == expected
      else { throw BatchNameFolder.changed }
      let entries = try Self.list(folder, on: remote, check: check)
      try BatchNameFolder.validate(
        [pair], against: entries, in: folder, profile: remote.p, check: check)
      try check()
      try prepare()
      try check()
      remote.readSession = nil
      defer { owner.refreshAfterBatch(in: folder) }
      _ = try remote.copyS3(
        source, destination, entry: pair.from, reviewed: (expected, session), check: check)
      #if DEBUG
        remote.onWriteStage?("s3DuplicateVerified")
      #endif
    }
  }

  func changeDAV(
    _ pair: BatchNameFolder.Pair, in folder: String, action: Remote.DAVAction,
    prepare: @escaping @Sendable () throws -> Void
  ) async throws {
    let operation: BatchNameOperation = action == .copy ? .duplicateDAV : .renameDAV
    guard owner.profile.allowsBatch(operation), operation.acceptsVersion(pair.from),
      BatchNameFolder.eligible(pair.from),
      BatchNameFolder.allowed(pair.to)
    else { throw BatchNameFolder.unavailable }
    try BatchNameFolder.requirePath(folder)
    let source = pair.source(in: folder)
    let destination = try owner.profile.url(pair.destination(in: folder))
    try await run { [owner] remote, check in
      let lock = try remote.davLock(source, matching: pair.from)
      try lock.requireWritable()
      guard lock == .clear else { throw BatchNameFolder.unavailable }
      try check()
      let entries = try Self.list(folder, on: remote, check: check)
      try BatchNameFolder.validate(
        [pair], against: entries, in: folder, profile: remote.p, check: check)
      let url = try remote.p.url(source)
      try check()
      try prepare()
      try check()
      remote.readSession = nil
      defer { owner.refreshAfterBatch(in: folder) }
      try remote.publishDAVFile(
        url, to: destination, entry: pair.from, action: action, check: check)
      #if DEBUG
        remote.onWriteStage?(action == .copy ? "davDuplicateCopied" : "davRenameMoved")
      #endif
    }
  }
}
