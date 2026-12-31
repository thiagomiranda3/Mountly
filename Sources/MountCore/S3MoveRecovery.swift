import Foundation

/// The published copy and the conditional DELETE address different keys.
/// Retain the bytes from the independent source proof across this gap.
/// All methods run on the same writer queue as the remote mutation.
final class S3MoveRecovery {
  let session: Storage.ReadSession
  let journal: Journal
  let output: DigestCopy
  private let size: Int64
  private var reservation: StagingSpace.Reservation?
  private var closed = false
  private var retained = false
  let attributes: S3Metadata

  fileprivate init(
    profile: Profile, source: String, entry: Entry, root: URL, session: Storage.ReadSession,
    attributes: S3Metadata
  ) throws {
    self.attributes = attributes
    self.session = session
    guard profile.kind == .s3, !entry.directory, entry.size >= 0, entry.versioned else {
      throw Self.unconfirmed
    }
    let record = try Journal(
      profile: profile, path: source, size: entry.size,
      version: entry.etag, base: root)
    journal = record
    size = entry.size
    do {
      let handle = try record.files.destination(record.file)
      output = DigestCopy(handle)
      reservation = try StagingSpace.reserve(handle.fileDescriptor, minimum: entry.size)
    } catch {
      record.files.removeIfUnchanged(payload: nil)
      throw error
    }
  }

  func prepare(destination: String) throws {
    let fd = output.handle.fileDescriptor
    try journal.files.checkDestination(journal.file, fd: fd, count: size)
    try StagingSpace.check(fd)
    try RecoverySync.commit(fd)
    try output.handle.close()
    closed = true
    reservation = nil
    guard try journal.files.verifiedDigest(journal.file) == output.written else {
      throw Self.unconfirmed
    }
    try journal.retainMove(to: destination, digest: output.written)
    try RecoverySync.directory(journal.folder)
    try RecoverySync.directory(journal.folder.deletingLastPathComponent())
    try RecoverySync.directory(
      journal.folder.deletingLastPathComponent().deletingLastPathComponent())
    try requireBackup()
    retained = true
  }

  func requireBackup() throws {
    try journal.files.requireVerified(journal.file, digest: output.written)
    try journal.files.requireOriginal("payload.plist")
    try journal.files.requireOriginal("journal.sqlite")
  }

  /// Before arming, the original has never been removed. Once armed,
  /// even cancellation and lost responses leave the sealed file intact.
  func finish(confirmed: Bool) {
    if !closed {
      journal.files.releaseUnusedSpace(output.handle.fileDescriptor)
      try? output.handle.close()
      closed = true
    }
    reservation = nil
    if !retained || confirmed {
      journal.files.removeIfUnchanged(payload: output.written)
    }
  }

  static var unconfirmed: Failure {
    Failure(
      L("Movimentação sem confirmação. Confira os dois nomes no S3 e as pendências no Mac."), 409)
  }
}

extension Remote {
  func moveDigest(
    _ path: String, entry: Entry, retaining: DigestCopy? = nil,
    check: () throws -> Void
  ) throws -> Data {
    if entry.size == 0 {
      return try digestEmptyWebFile(path, entry: entry, check: check)
    }
    return try streamDigest(path, entry: entry, retaining: retaining, check: check)
  }

  /// A matching leaf under a missing or ambiguous parent is not a
  /// destination that Finder can resolve. Bypass cached listings here.
  func requireMovePath(
    _ path: String, entry: Entry, source: String, original: Entry?, check: () throws -> Void
  ) throws {
    let parts = try pathParts(path)
    guard !parts.isEmpty, let sourceName = source.remoteName else {
      throw S3MoveRecovery.unconfirmed
    }
    let origin = parent(source)
    var checkedSource = false
    func requireSource(_ entries: [Entry]) throws {
      var found = false
      for (index, item) in entries.enumerated() {
        if index.isMultiple(of: 512) { try check() }
        guard item.name.utf8.elementsEqual(sourceName.utf8) else { continue }
        guard !found, let original, item.matchesExactly(original) else {
          throw S3MoveRecovery.unconfirmed
        }
        found = true
      }
      guard found == (original != nil) else { throw S3MoveRecovery.unconfirmed }
      checkedSource = true
    }
    var folder = ""
    for (index, name) in parts.enumerated() {
      try check()
      let entries = try list(folder)
      if folder.utf8.elementsEqual(origin.utf8) { try requireSource(entries) }
      let key = BatchNameFolder.key(name)
      var found: Entry?
      for (offset, item) in entries.enumerated() {
        if offset.isMultiple(of: 512) { try check() }
        guard BatchNameFolder.key(item.name) == key else { continue }
        guard found == nil, name.utf8.elementsEqual(item.name.utf8) else {
          throw S3MoveRecovery.unconfirmed
        }
        found = item
      }
      guard let found else { throw S3MoveRecovery.unconfirmed }
      if index == parts.count - 1 {
        guard found.matchesExactly(entry) else { throw S3MoveRecovery.unconfirmed }
      } else {
        guard found.directory else { throw S3MoveRecovery.unconfirmed }
        folder = folder.appendingRemote(name)
      }
    }
    if !checkedSource {
      try check()
      try requireSource(list(origin))
    }
  }

  func moveS3(
    _ source: String, to dest: String, entry: Entry, root: URL, session: Storage.ReadSession,
    check: () throws -> Void
  ) throws {
    try check()
    // Do not allocate an entire local file on a volume which cannot
    // safely remove the source, even for a very large object.
    var version: String?
    let metadata = try s3Metadata(
      p.url(source), matching: entry.etag, reading: session, onVersion: { version = $0 })
    try removalHistory(source, entry: entry, version: version, tag: entry.etag, check: check)
    try check()
    let backup = try S3MoveRecovery(
      profile: p, source: source, entry: entry, root: root, session: session, attributes: metadata)
    var confirmed = false
    defer { backup.finish(confirmed: confirmed) }
    let copy = try copyS3(source, dest, entry: entry, moving: backup, check: check)
    try check()
    try backup.prepare(destination: dest)
    #if DEBUG
      onWriteStage?("moveSealed")
    #endif
    try check()
    try deleteS3(source, entry: entry, expectedVersion: version) {
      try check()
      try backup.requireBackup()
    }
    #if DEBUG
      onWriteStage?("moveDeleted")
    #endif
    try check()
    let prior = readSession
    readSession = session
    defer { readSession = prior }
    // Only a confirmed removal followed by independent proof of the
    // destination releases the local original. Never undo a peer's edit.
    guard try moveDigest(dest, entry: copy, check: check) == backup.output.written
    else { throw S3MoveRecovery.unconfirmed }
    try confirmMetadata(metadata, url: p.url(dest), etag: copy.etag)
    try requireMovePath(dest, entry: copy, source: source, original: nil, check: check)
    try check()
    try backup.requireBackup()
    confirmed = true
  }
}
