import Foundation

/// Ask the device to commit the data before allowing a state transition.
/// Filesystems that explicitly do not implement F_FULLFSYNC still need fsync.
/// Other I/O errors are fatal. Never treat a failed flush as a successful write.
enum RecoverySync {
  static func commit(_ fd: Int32) throws {
    if try !fullSync(fd) { try submit(fd) }
  }

  /// Return false only when full device synchronization is unsupported.
  static func fullSync(_ fd: Int32) throws -> Bool {
    while Darwin.fcntl(fd, F_FULLFSYNC) < 0 {
      let reason = errno
      if reason == EINTR { continue }
      guard reason == ENOTSUP || reason == EINVAL || reason == ENOTTY else {
        throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
      }
      return false
    }
    return true
  }

  static func submit(_ fd: Int32) throws {
    while Darwin.fsync(fd) < 0 {
      let reason = errno
      if reason != EINTR { throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO) }
    }
  }

  static func directory(_ folder: URL) throws {
    let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    try commit(fd)
  }
}

/// Independent of SQLite, and restricted to saving a new local copy.
/// The receipt is never accepted as authority for a remote operation or deletion.
package struct RecoveryPayload: Sendable {
  private struct Receipt: Codable, Equatable, Sendable {
    let profile: UUID
    let folder: UUID
    let path: String
    let count: Int64
    let digest: Data
  }
  private static let receipt = "payload.plist"
  private static var invalid: Failure { Failure(L("Registro incompleto.")) }
  private let folder: URL
  private let profile: UUID
  private let proof: Receipt?
  package var name: String? { proof?.path.remoteName }
  package var label: String { name ?? String(folder.lastPathComponent.prefix(8)) }

  static func seal(_ record: PendingUpload, digest: Data) throws {
    let root = record.id.deletingLastPathComponent()
    guard let profile = UUID(uuidString: root.lastPathComponent),
      let id = UUID(uuidString: record.id.lastPathComponent), digest.count == 32
    else { throw invalid }
    let fd = Darwin.open(record.file.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw invalid }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid()
    else { throw invalid }
    try RecoverySync.commit(fd)
    let saved = Receipt(
      profile: profile, folder: id, path: record.path, count: info.st_size,
      digest: digest)
    try DiskState.write(
      saved, to: record.id.appending(path: receipt), durable: true, exclusive: true)
    try RecoverySync.directory(root)
  }

  package init(folder: URL, profile: UUID) throws {
    self.folder = folder
    self.profile = profile
    let directory = folder.deletingLastPathComponent()
    guard directory.lastPathComponent == profile.uuidString,
      let id = UUID(uuidString: folder.lastPathComponent)
    else { throw Self.invalid }
    var info = stat()
    for parent in [directory, folder] {
      guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == geteuid()
      else { throw Self.invalid }
    }
    let data = folder.appending(path: "upload.data")
    guard lstat(data.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid()
    else { throw Self.invalid }
    if let saved = try? DiskState.read(
      Receipt.self, from: folder.appending(path: Self.receipt),
      maximumBytes: 16384, allowLegacy: { _ in false }),
      saved.profile == profile, saved.folder == id, saved.digest.count == 32, saved.count >= 0,
      let parts = try? pathParts(saved.path), !parts.isEmpty,
      saved.path.utf8.elementsEqual(parts.joined(separator: "/").utf8)
    {
      proof = saved
    } else {
      proof = nil
    }
  }

  @concurrent package func save(
    to destination: URL, in parent: LocalCopyFolder? = nil
  ) async throws -> Bool {
    try await RecoveryIO.perform(for: profile) { try saveCopy(to: destination, in: parent) }
  }

  private func saveCopy(to destination: URL, in parent: LocalCopyFolder?) throws -> Bool {
    try Task.checkCancellation()
    let observed = try Self(folder: folder, profile: profile)
    let initial = try PendingUpload.copyPayload(
      folder.appending(path: "upload.data"), to: destination, in: parent)
    guard let proof, proof == observed.proof, initial.bytes == proof.count,
      initial.digest == proof.digest, let after = try? Self(folder: folder, profile: profile)
    else { return false }
    return after.proof == proof
  }
}
