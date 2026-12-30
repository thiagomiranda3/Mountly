import Foundation

/// An inode alone can be reused after a file disappears. Preserve the
/// creation time as well, including when reopening a saved copy.
struct CopyNode: Codable, Equatable, Sendable {
  let device: dev_t
  let inode: ino_t
  let birth: Int
  let nanos: Int

  init(_ info: stat) {
    device = info.st_dev
    inode = info.st_ino
    birth = info.st_birthtimespec.tv_sec
    nanos = info.st_birthtimespec.tv_nsec
  }

  // Only usable across device numbers after confirming the volume UUID.
  func sameIdentity(as other: CopyNode) -> Bool {
    inode == other.inode && birth == other.birth && nanos == other.nanos
  }

  static var changed: Failure {
    Failure(L("Cópia parcial incompatível ou em uso. Preserve-a e escolha outro nome."), 412)
  }
}

/// Device numbers can be reassigned at mount time. Only the UUID of a
/// local volume with persistent file IDs can bridge two different devices.
/// Live I/O still requires the exact device on the open descriptor.
struct CopyVolume: Sendable {
  let device: dev_t
  let uuid: UUID?

  init(at folder: URL, device: dev_t) {
    self.device = device
    let values = try? folder.resourceValues(forKeys: [
      .volumeIsLocalKey, .volumeSupportsPersistentIDsKey, .volumeUUIDStringKey,
    ])
    if values?.volumeIsLocal == true, values?.volumeSupportsPersistentIDs == true,
      let id = values?.volumeUUIDString
    {
      uuid = UUID(uuidString: id)
    } else {
      uuid = nil
    }
  }

  func matches(_ recorded: CopyNode, volume: UUID?, current: CopyNode) -> Bool {
    guard current.device == device else { return false }
    guard let volume else { return recorded == current }
    return volume == uuid && recorded.sameIdentity(as: current)
  }
}

struct CopyStamp: Codable, Equatable, Sendable {
  let node: CopyNode
  let modified: EditSession.Stamp
  let changed: Int
  let nanos: Int

  init(_ info: stat) throws {
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
      throw CopyNode.changed
    }
    node = CopyNode(info)
    modified = EditSession.Stamp(info)
    changed = info.st_ctimespec.tv_sec
    nanos = info.st_ctimespec.tv_nsec
  }

  init(_ fd: Int32) throws {
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw CopyNode.changed }
    try self.init(info)
  }

  /// Isolate the checked name before removing it. If another process
  /// won the rename race, preserve its file and restore the name only
  /// when that can still be done without replacing anything.
  func remove(_ name: String, in directory: Int32) throws {
    let retired = ".retiring-" + UUID().uuidString
    guard validComponent(name), try CopyStamp(at: name, in: directory) == self,
      renameatx_np(directory, name, directory, retired, UInt32(RENAME_EXCL)) == 0
    else { throw CopyNode.changed }
    do {
      let moved = try CopyStamp(at: retired, in: directory)
      guard moved.node == node, moved.modified == modified,
        unlinkat(directory, retired, 0) == 0
      else { throw CopyNode.changed }
    } catch {
      _ = renameatx_np(directory, retired, directory, name, UInt32(RENAME_EXCL))
      throw error
    }
  }

  init(at path: String, in folder: Int32 = AT_FDCWD) throws {
    var info = stat()
    guard fstatat(folder, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw CopyNode.changed }
    try self.init(info)
  }
}

/// One writer, one open file. Refuse to adopt another writer's changes
/// during a network wait, even when that writer keeps the same length.
final class CopyStage {
  let file: FileHandle
  let url: URL
  private(set) var stamp: CopyStamp
  private let path: String
  private let parent: FileHandle?

  init(_ file: FileHandle, at url: URL, parent: FileHandle? = nil) throws {
    self.parent = parent
    self.file = file
    self.url = url
    path = url.path
    stamp = try CopyStamp(file.fileDescriptor)
    try validate()
  }

  convenience init(in directory: URL, selected: LocalCopyFolder? = nil) throws {
    let file = directory.appendingPathComponent(".Mountly-\(UUID().uuidString).partial")
    try selected?.requireParent(of: file)
    try self.init(exclusive: file, parent: selected?.handle)
  }

  convenience init(exclusive url: URL, parent: FileHandle? = nil) throws {
    let flags = O_RDWR | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC
    let fd: Int32
    if let parent {
      guard validComponent(url.lastPathComponent) else { throw CopyNode.changed }
      fd = openat(parent.fileDescriptor, url.lastPathComponent, flags, 0o600)
    } else {
      fd = Darwin.open(url.path, flags, 0o600)
    }
    guard fd >= 0 else { throw Failure(L("Não foi possível criar a cópia local.")) }
    try self.init(FileHandle(fileDescriptor: fd, closeOnDealloc: true), at: url, parent: parent)
    guard stamp.modified.bytes == 0 else { throw CopyNode.changed }
  }

  // Empty exFAT files do not have a cluster yet. The placeholder inode
  // may become the first cluster during a write or later at fsync. Accept
  // that one transition only through the original descriptor.
  private func firstCluster(_ current: CopyStamp) -> Bool {
    stamp.node.inode > UInt64(Int64.max) && current.node.inode <= UInt64(Int64.max)
      && current.modified.bytes > 0 && current.node.device == stamp.node.device
      && current.node.birth == stamp.node.birth && current.node.nanos == stamp.node.nanos
      && Mount.isImage(url)
  }

  func validate() throws {
    let current = try CopyStamp(at: path)
    if current == stamp { return }
    // The driver can finish the write in a later 10 ms timestamp slot.
    // The installer checks all bytes against the reviewed remote digest.
    guard firstCluster(current), current.modified.bytes == stamp.modified.bytes,
      try CopyStamp(file.fileDescriptor) == current
    else { throw CopyNode.changed }
    stamp = current
  }

  private func updated(size: Int64, settingDate: Bool = false) throws {
    let current = try CopyStamp(file.fileDescriptor)
    guard current.modified.bytes == size, current.node.device == stamp.node.device else {
      throw CopyNode.changed
    }
    if current.node.inode != stamp.node.inode {
      guard firstCluster(current), try CopyStamp(at: path) == current else {
        throw CopyNode.changed
      }
    } else if !settingDate && current.node != stamp.node {
      throw CopyNode.changed
    }
    stamp = current
  }

  func append(_ bytes: Data, contentIn directory: Int32? = nil) throws {
    if let directory {
      // The checkpoint has already verified the directory's path. Use
      // its locked descriptor for each chunk rather than walk it again.
      guard try CopyStamp(at: "content", in: directory) == stamp else { throw CopyNode.changed }
    } else {
      try validate()
    }
    try file.write(contentsOf: bytes)
    try updated(size: stamp.modified.bytes + Int64(bytes.count))
  }

  func restorePrefix(_ size: Int64) throws {
    try validate()
    guard size >= 0, size <= stamp.modified.bytes else { throw CopyNode.changed }
    if size < stamp.modified.bytes {
      try file.truncate(atOffset: UInt64(size))
      try updated(size: size)
    }
    try file.seek(toOffset: UInt64(size))
  }

  func setModificationDate(_ date: Date) throws {
    let seconds = date.timeIntervalSince1970
    guard seconds.isFinite, seconds > 0, seconds < 253_402_300_800 else { return }
    try validate()
    var info = stat()
    guard fstat(file.fileDescriptor, &info) == 0, try CopyStamp(info) == stamp else {
      throw CopyNode.changed
    }
    let whole = seconds.rounded(.down)
    let mtime = timespec(tv_sec: Int(whole), tv_nsec: Int((seconds - whole) * 1e9))
    if futimens(file.fileDescriptor, [info.st_atimespec, mtime]) == 0 {
      // A server date older than the local file can move its birth date too.
      try updated(size: stamp.modified.bytes, settingDate: true)
    }
  }

  func digest(control: DownloadControl, since sequence: UInt64) throws -> Data {
    try validate()
    let result = try CopyDigestReader.digest(
      file.fileDescriptor, matching: stamp, control: control, since: sequence)
    try validate()
    return result
  }

  func publish(
    to destination: URL, size: Int64, directory: Int32 = AT_FDCWD, target: BatchTarget? = nil,
    selected: LocalCopyFolder? = nil
  ) throws {
    try validate()
    let source = directory == AT_FDCWD ? (parent?.fileDescriptor ?? directory) : directory
    let name = source == AT_FDCWD ? url.path : url.lastPathComponent
    guard stamp.modified.bytes == size, try CopyStamp(file.fileDescriptor) == stamp else {
      throw CopyNode.changed
    }
    if let target {
      try target.install(name, in: source, as: destination)
    } else {
      try LocalCopyFolder.install(
        name, from: source, to: destination, parent: selected,
        failure: Failure(L("Não foi possível publicar a cópia sem substituir o destino.")))
    }
  }

  func removeIfUnchanged() {
    guard (try? CopyStamp(at: url.path)) == stamp, (try? CopyStamp(file.fileDescriptor)) == stamp
    else { return }
    if let parent {
      try? stamp.remove(url.lastPathComponent, in: parent.fileDescriptor)
    } else {
      _ = unlink(url.path)
    }
  }
}
