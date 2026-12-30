import CryptoKit
import Foundation

/// Keep the original binary plist readable by older Mountly versions. On
/// macOS the extended attribute and payload travel in the same atomic rename.
enum DiskState {
  private static let attribute = "io.github.thiagomiranda3.Mountly.state-sha256"
  private static func checksum(_ data: Data, _ url: URL) -> Data {
    var hash = SHA256()
    for component in [url.deletingLastPathComponent().lastPathComponent, url.lastPathComponent] {
      hash.update(data: Data(component.utf8))
      hash.update(data: Data([0]))
    }
    hash.update(data: data)
    return Data(hash.finalize())
  }

  private static func damaged(_ url: URL) -> Failure {
    Failure(
      L("Não foi possível conferir o estado do disco. Preserve a pasta de edição para recuperação.")
        + " " + url.lastPathComponent)
  }

  static func read<T: Decodable>(
    _ type: T.Type, from url: URL, maximumBytes: Int = .max, relativeTo directory: Int32? = nil,
    allowLegacy: (T) -> Bool = { _ in true }
  ) throws -> T {
    try readWithSeal(
      type, from: url, maximumBytes: maximumBytes, relativeTo: directory,
      allowLegacy: allowLegacy
    ).value
  }

  /// Return the seal checked against these exact bytes. A second open or
  /// attribute lookup could bind consent to a different file.
  static func readWithSeal<T: Decodable>(
    _ type: T.Type, from url: URL, maximumBytes: Int, relativeTo directory: Int32?,
    allowLegacy: (T) -> Bool
  ) throws -> (value: T, seal: Data?) {
    let path = directory == nil ? url.path : url.lastPathComponent
    let fd = openat(directory ?? AT_FDCWD, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw damaged(url) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
      info.st_size <= maximumBytes, info.st_size < Int.max
    else {
      throw damaged(url)
    }
    var expected = Data(count: 32)
    let size = expected.withUnsafeMutableBytes {
      fgetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0)
    }
    let legacy = size == -1 && errno == ENOATTR
    guard legacy || size == expected.count,
      let data = try file.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
      legacy || expected == checksum(data, url)
    else { throw damaged(url) }
    do {
      let value = try PropertyListDecoder().decode(type, from: data)
      guard !legacy || allowLegacy(value) else { throw damaged(url) }
      return (value, legacy ? nil : expected)
    } catch { throw damaged(url) }
  }

  private static func encode<T: Encodable>(_ state: T) throws -> Data {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    return try encoder.encode(state)
  }

  private static func seal(_ data: Data, at url: URL, file: FileHandle) throws {
    try file.write(contentsOf: data)
    let digest = checksum(data, url)
    let result = digest.withUnsafeBytes {
      fsetxattr(file.fileDescriptor, attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
    }
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }

  /// Commit a new, bounded record relative to a pinned directory. A
  /// parent change must never redirect this write or its cleanup.
  static func create<T: Encodable>(
    _ state: T, at url: URL, relativeTo directory: Int32, maximumBytes: Int,
    validate: () throws -> Void
  ) throws {
    let data = try encode(state)
    guard data.count <= maximumBytes else { throw POSIXError(.EFBIG) }
    try Task.checkCancellation()
    try validate()
    let name = url.lastPathComponent
    guard validComponent(name) else { throw damaged(url) }
    let tmp = ".state-" + UUID().uuidString
    let fd = openat(directory, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var staged = try CopyStamp(fd)
    var published = false
    defer {
      // Never adopt an unexpected write when deciding what to remove.
      if !published { try? staged.remove(tmp, in: directory) }
    }
    try seal(data, at: url, file: file)
    let written = try CopyStamp(fd)
    guard written.node == staged.node, written.modified.bytes == data.count else {
      throw damaged(url)
    }
    staged = written
    try RecoverySync.commit(fd)
    try Task.checkCancellation()
    try validate()
    guard try CopyStamp(at: tmp, in: directory) == written else { throw damaged(url) }
    try Task.checkCancellation()
    guard renameatx_np(directory, tmp, directory, name, UInt32(RENAME_EXCL)) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    published = true
    try RecoverySync.commit(directory)
    let current = try CopyStamp(fd)
    guard current.node == written.node, current.modified == written.modified,
      try CopyStamp(at: name, in: directory) == current
    else { throw damaged(url) }
  }

  static func write<T: Encodable>(
    _ state: T, to url: URL, durable: Bool = false, exclusive: Bool = false
  ) throws {
    let data = try encode(state)
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".state-" + UUID().uuidString)
    let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer {
      try? file.close()
      unlink(tmp.path)
    }
    try seal(data, at: url, file: file)
    if durable { try RecoverySync.commit(fd) } else { try file.synchronize() }
    let renamed = exclusive
      ? renamex_np(tmp.path, url.path, UInt32(RENAME_EXCL)) : rename(tmp.path, url.path)
    guard renamed == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    if durable { try RecoverySync.directory(url.deletingLastPathComponent()) }
  }
}
