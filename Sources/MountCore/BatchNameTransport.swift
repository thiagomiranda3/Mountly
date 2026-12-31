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
    try await listings(BatchDirectories(path)).source
  }

  func listings(_ directories: BatchDirectories) async throws -> BatchDirectories.Listings {
    try await run { remote, check in
      try directories.read(check: check) { try remote.list($0) }
    }
  }

  // Do not hold the listings through the upload, including on a name clash.
  private static func validate(
    _ pair: BatchNameFolder.Pair, in directories: BatchDirectories, on remote: Remote,
    check: () throws -> Void
  ) throws {
    let entries = try directories.read(check: check) { try remote.list($0) }
    try BatchNameFolder.validate(
      [pair], against: entries.source, in: directories.source, profile: remote.p,
      destination: entries.separate, check: check)
  }

  func digest(_ path: String, entry: Entry, retaining: DigestCopy? = nil) async throws -> Data {
    guard BatchNameFolder.eligible(entry),
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true
    else {
      throw BatchNameFolder.unavailable
    }
    return try await run { remote, check in
      if remote.p.kind == .s3 {
        return try remote.batchS3Digest(path, entry, retaining: retaining, check: check)
      }
      return try remote.digestDAVFile(path, entry: entry, retaining: retaining, check: check)
    }
  }

  /// Never route an S3 operation through the WebDAV mutation path.
  /// The reviewed source must still match just before reserving the row.
  func duplicate(
    _ pair: BatchNameFolder.Pair, in directories: BatchDirectories, expected: Data,
    prepare: @escaping @Sendable () throws -> Void
  ) async throws {
    guard owner.profile.batchNameOperation == .duplicateS3, expected.count == 32,
      BatchNameFolder.eligible(pair.from), BatchNameFolder.canDuplicate(pair.from),
      BatchNameFolder.allowed(pair.to)
    else { throw BatchNameFolder.unavailable }
    let source = pair.source(in: directories.source)
    let destination = pair.destination(in: directories.destination)
    try await run { [owner] remote, check in
      guard let session = remote.readSession,
        try remote.batchS3Digest(source, pair.from, check: check) == expected
      else { throw BatchNameFolder.changed }
      try Self.validate(pair, in: directories, on: remote, check: check)
      try check()
      try prepare()
      try check()
      remote.readSession = nil
      defer { owner.refreshAfterBatch(in: directories.destination) }
      _ = try remote.copyS3(
        source, destination, entry: pair.from, reviewed: (expected, session, directories),
        check: check)
      #if DEBUG
        remote.onWriteStage?("s3DuplicateVerified")
      #endif
    }
  }

  func reviewS3Rename(_ path: String, entry: Entry) async throws -> Data {
    guard owner.profile.allowsBatch(.renameS3) else { throw BatchNameFolder.unavailable }
    return try await run { remote, check in
      try remote.s3RenameRevision(path, entry: entry, check: check).identity
    }
  }

  func renameS3(
    _ pair: BatchNameFolder.Pair, in directories: BatchDirectories, expected: Data, revision: Data,
    prepare: @escaping @Sendable () throws -> Void,
    protect: @escaping @Sendable () throws -> Void
  ) async throws {
    guard owner.profile.allowsBatch(.renameS3), directories.copyTo == nil,
      expected.count == 32, revision.count == 32,
      BatchNameFolder.eligible(pair.from), BatchNameOperation.renameS3.acceptsVersion(pair.from),
      BatchNameFolder.allowed(pair.to)
    else { throw BatchNameFolder.unavailable }
    let source = pair.source(in: directories.source)
    try await run { [owner] remote, check in
      let pinned = try remote.s3RenameRevision(
        source, entry: pair.from, check: check)
      guard pinned.identity == revision, let session = remote.readSession else {
        throw BatchNameFolder.changed
      }
      try Self.validate(pair, in: directories, on: remote, check: check)
      try check()
      try prepare()
      defer { owner.refreshAfterBatch(in: directories.source) }
      try remote.renameReviewedS3(
        pair, in: directories, expected: expected, pinned: pinned, session: session,
        protect: protect, check: check)
    }
  }

  func changeDAV(
    _ pair: BatchNameFolder.Pair, in directories: BatchDirectories, action: Remote.DAVAction,
    prepare: @escaping @Sendable () throws -> Void
  ) async throws {
    let operation: BatchNameOperation = action == .copy ? .duplicateDAV : .renameDAV
    guard owner.profile.allowsBatch(operation), operation.acceptsVersion(pair.from),
      operation.duplicating || directories.copyTo == nil,
      BatchNameFolder.eligible(pair.from),
      BatchNameFolder.allowed(pair.to)
    else { throw BatchNameFolder.unavailable }
    let source = pair.source(in: directories.source)
    let destination = try owner.profile.url(pair.destination(in: directories.destination))
    try await run { [owner] remote, check in
      let lock = try remote.davLock(source, matching: pair.from)
      try lock.requireWritable()
      guard lock == .clear else { throw BatchNameFolder.unavailable }
      try check()
      try Self.validate(pair, in: directories, on: remote, check: check)
      let url = try remote.p.url(source)
      try check()
      try prepare()
      try check()
      remote.readSession = nil
      defer { owner.refreshAfterBatch(in: directories.destination) }
      try remote.publishDAVFile(
        url, to: destination, entry: pair.from, action: action, check: check)
      #if DEBUG
        remote.onWriteStage?(action == .copy ? "davDuplicateCopied" : "davRenameMoved")
      #endif
    }
  }
}
