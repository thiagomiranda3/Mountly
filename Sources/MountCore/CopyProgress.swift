import Foundation

/// The receipt describes its own file identity as well as the payload. Only
/// operate relative to the directory that was locked, including on errors.
struct CopyProgress {
  static let name = "progress.plist"
  let stamp: CopyStamp
  let data: Data

  static func read(in directory: Int32, name: String = name) throws -> Self {
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw CopyNode.changed }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    let initial = try CopyStamp(fd)
    guard (1...65536).contains(initial.modified.bytes),
      let bytes = try handle.readChunk(upToCount: Int(initial.modified.bytes)),
      bytes.count == initial.modified.bytes, try CopyStamp(fd) == initial,
      try CopyStamp(at: name, in: directory) == initial
    else { throw CopyNode.changed }
    return Self(stamp: initial, data: bytes)
  }

  func validate(in directory: Int32, name: String = name) throws {
    guard try CopyStamp(at: name, in: directory) == stamp else { throw CopyNode.changed }
  }

  /// Atomically exchange receipts. A normal rename would destroy whatever
  /// happened to be at the name between the last check and the syscall.
  static func write(
    in directory: Int32, replacing previous: Self?, name: String = name, durable: Bool = false,
    encode: (CopyNode) throws -> Data, validate: () throws -> Void
  ) throws -> Self {
    guard validComponent(name) else { throw CopyNode.changed }
    let temp = ".progress-" + UUID().uuidString
    let fd = openat(directory, temp, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var installed = false
    defer {
      if !installed, let opened = try? CopyStamp(fd),
        (try? CopyStamp(at: temp, in: directory)) == opened
      {
        _ = unlinkat(directory, temp, 0)
      }
      try? handle.close()
    }
    let node = try CopyStamp(fd).node
    let bytes = try encode(node)
    guard (1...65536).contains(bytes.count) else { throw CopyNode.changed }
    try handle.write(contentsOf: bytes)
    if durable { try RecoverySync.commit(fd) } else { try handle.synchronize() }
    try validate()
    try previous?.validate(in: directory, name: name)
    let staged = try CopyStamp(fd)
    guard node == staged.node, staged.modified.bytes == bytes.count,
      try CopyStamp(at: temp, in: directory) == staged
    else { throw CopyNode.changed }
    let flag = previous == nil ? RENAME_EXCL : RENAME_SWAP
    guard renameatx_np(directory, temp, directory, name, UInt32(flag)) == 0 else {
      throw CopyNode.changed
    }
    installed = true
    if durable { try RecoverySync.commit(directory) }
    let current = try CopyStamp(fd)
    guard current.node == node, current.modified == staged.modified,
      try CopyStamp(at: name, in: directory) == current
    else { throw CopyNode.changed }

    if let previous {
      // The exchange can change ctime. Compare the old inode, mtime and
      // exact contents before removing the displaced file. Keep both on
      // any ambiguity instead of overwriting a third concurrent change.
      let old = try read(in: directory, name: temp)
      guard old.stamp.node == previous.stamp.node,
        old.stamp.modified == previous.stamp.modified, old.data == previous.data,
        try CopyStamp(at: temp, in: directory) == old.stamp,
        unlinkat(directory, temp, 0) == 0
      else { throw CopyNode.changed }
    }
    return Self(stamp: current, data: bytes)
  }
}
