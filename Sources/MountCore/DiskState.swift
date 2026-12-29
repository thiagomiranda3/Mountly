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
    _ type: T.Type, from url: URL, maximumBytes: Int = .max,
    allowLegacy: (T) -> Bool = { _ in true }
  ) throws -> T {
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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
      return value
    } catch { throw damaged(url) }
  }

  static func write<T: Encodable>(
    _ state: T, to url: URL, durable: Bool = false, exclusive: Bool = false
  ) throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = try encoder.encode(state)
    let digest = checksum(data, url)
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".state-" + UUID().uuidString)
    let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer {
      try? file.close()
      unlink(tmp.path)
    }
    try file.write(contentsOf: data)
    let result = digest.withUnsafeBytes {
      fsetxattr(fd, attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
    }
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    if durable { try RecoverySync.commit(fd) } else { try file.synchronize() }
    let renamed = exclusive
      ? renamex_np(tmp.path, url.path, UInt32(RENAME_EXCL)) : rename(tmp.path, url.path)
    guard renamed == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    if durable { try RecoverySync.directory(url.deletingLastPathComponent()) }
  }
}
