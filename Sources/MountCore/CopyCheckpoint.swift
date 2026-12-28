import CryptoKit
import Foundation

/// Used only for explicit copies to a user-selected local destination. Each
/// checkpoint describes a synchronized prefix, never a completed destination.
final class CopyCheckpoint {
  private struct Record: Codable {
    let source: String
    let version: Data
    let size: Int64
    let offset: Int64
    let digest: Data
  }
  static func folder(for destination: URL) -> URL {
    let name = SHA256.hash(data: Data(destination.lastPathComponent.utf8))
      .map { String(format: "%02x", $0) }.joined()
    return destination.deletingLastPathComponent().appendingPathComponent(
      ".Mountly-" + name + ".partial", isDirectory: true)
  }

  private let directory: URL
  private let lockFD: Int32
  #if DEBUG
    func duplicateLockForTest() -> Int32 { dup(lockFD) }
  #endif
  private let source: String
  private let entry: Entry
  private var metadata: URL { directory.appendingPathComponent("progress.plist") }
  let temp: URL
  let file: FileHandle
  private(set) var hash = SHA256()
  private(set) var offset: Int64 = 0
  private var durable: Int64 = 0

  private static var incompatible: Failure {
    Failure(L("Cópia parcial incompatível ou em uso. Preserve-a e escolha outro nome."), 412)
  }

  init(profile: Profile, path: String, entry: Entry, destination: URL) throws {
    guard profile.kind.web, entry.versioned, entry.size >= 0 else { throw Self.incompatible }
    // Bind the version and destination as well as the profile. An accidental
    // single-field change in a plist must not retarget a previous prefix.
    let identity = [
      profile.recoveryTarget(path), entry.etag, String(entry.size),
      destination.lastPathComponent,
    ].joined(separator: "\0")
    source = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    self.entry = entry
    directory = Self.folder(for: destination)
    temp = directory.appendingPathComponent("content")
    let created = mkdir(directory.path, 0o700) == 0
    guard created || errno == EEXIST else { throw Self.incompatible }
    let dirFD = Darwin.open(
      directory.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard dirFD >= 0 else { throw Self.incompatible }
    var info = stat()
    guard flock(dirFD, LOCK_EX | LOCK_NB) == 0, fstat(dirFD, &info) == 0,
      info.st_uid == geteuid(), info.st_mode & 0o077 == 0
    else {
      close(dirFD)
      if created { rmdir(directory.path) }
      throw Self.incompatible
    }
    let fd = openat(
      dirFD, "content",
      O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (created ? O_CREAT | O_EXCL : 0), 0o600)
    guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid()
    else {
      if fd >= 0 { close(fd) }
      close(dirFD)
      if created { rmdir(directory.path) }
      throw Self.incompatible
    }
    lockFD = dirFD
    file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    if created {
      do { try save() } catch {
        clean()
        throw error
      }
    } else {
      try restore()
    }
  }

  deinit {
    // Closing just one descriptor does not release flock when a child or
    // another descriptor still references the same open file description.
    _ = flock(lockFD, LOCK_UN)
    close(lockFD)
  }

  private func restore() throws {
    var info = stat()
    guard lstat(metadata.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size <= 65536,
      let record = try? PropertyListDecoder().decode(Record.self, from: Data(contentsOf: metadata)),
      record.source == source, record.version == Data(entry.etag.utf8),
      record.size == entry.size, (0...entry.size).contains(record.offset)
    else { throw Self.incompatible }
    while offset < record.offset {
      try Task.checkCancellation()
      let count = Int(min(1 << 20, record.offset - offset))
      guard let data = try autoreleasepool(invoking: { try file.read(upToCount: count) }),
        !data.isEmpty
      else { throw Self.incompatible }
      hash.update(data: data)
      offset += Int64(data.count)
    }
    guard Data(hash.finalize()) == record.digest else { throw Self.incompatible }
    // Discard only bytes beyond a verified checkpoint after a process exit.
    try file.truncate(atOffset: UInt64(offset))
    try file.seek(toOffset: UInt64(offset))
    durable = offset
  }

  func append(_ bytes: Data) throws {
    guard Int64(bytes.count) <= entry.size - offset else { throw Self.incompatible }
    try file.write(contentsOf: bytes)
    hash.update(data: bytes)
    offset += Int64(bytes.count)
    if offset - durable >= 16 << 20 { try save() }
  }

  func save() throws {
    try file.synchronize()
    let record = Record(
      source: source, version: Data(entry.etag.utf8), size: entry.size,
      offset: offset, digest: Data(hash.finalize()))
    try writeState(record, to: metadata)
    durable = offset
  }

  func clean() {
    // Do not recursively delete an existing directory.
    unlinkat(lockFD, "content", 0)
    unlinkat(lockFD, "progress.plist", 0)
    rmdir(directory.path)
  }
}
