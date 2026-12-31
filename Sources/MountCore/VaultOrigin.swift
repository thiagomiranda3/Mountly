import Foundation

/// Keep macOS quarantine on local vault copies. Treat its contents as
/// opaque. Only a freshly created file may receive an additional record.
/// Never replace or clear protections assigned by the system.
struct VaultOrigin: Equatable, Sendable {
  private static let key = "com.apple.quarantine"
  private let record: Data?

  init(_ fd: Int32) throws {
    let size = fgetxattr(fd, Self.key, nil, 0, 0, 0)
    if size < 0 && errno == ENOATTR {
      record = nil
      return
    }
    guard size > 0 && size <= 65536 else { throw LocalVault.invalid }
    var data = Data(count: size)
    guard
      data.withUnsafeMutableBytes({
        fgetxattr(fd, Self.key, $0.baseAddress, size, 0, 0)
      }) == size
    else { throw LocalVault.invalid }
    record = data
  }

  func preserve(on fd: Int32) throws {
    guard let record else { return }
    let current = try Self(fd)
    if current == self { return }
    guard current.record == nil,
      record.withUnsafeBytes({
        fsetxattr(fd, Self.key, $0.baseAddress, $0.count, 0, XATTR_CREATE)
      }) == 0, try Self(fd) == self
    else { throw LocalVault.invalid }
  }

  func inheriting(_ parent: Self) throws -> Self {
    guard record != nil else { return parent }
    guard parent.record == nil || parent == self else {
      throw Failure(
        L(
          "As informações de origem dos arquivos do cofre divergem. Preserve as cópias para revisão."
        ))
    }
    return self
  }

  init(in folder: FileHandle, files: VaultWorkspace.Output) throws {
    var origin = try Self(folder.fileDescriptor)
    for (name, stamp) in files {
      let fd = openat(folder.fileDescriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { throw LocalVault.invalid }
      defer { close(fd) }
      guard try CopyStamp(fd) == stamp else { throw LocalVault.invalid }
      origin = try Self(fd).inheriting(origin)
    }
    self = origin
  }
}
