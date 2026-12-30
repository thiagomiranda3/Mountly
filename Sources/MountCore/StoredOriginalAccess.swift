import Darwin
import Foundation

/// Access to one ejected disk. This never creates a session, opens the
/// write shadow, loads the change queue or contacts a provider. Scans
/// and exports use a shared lease. Repair requires an exclusive lease.
/// Browsing the results keeps no lock or descriptor.
final class StoredOriginalAccess: Sendable {
  struct Identity: Equatable, Sendable {
    let folder: CopyNode
    let lock: CopyNode
    let archive: CopyNode
    let index: CopyStamp
  }

  let folder: URL
  let archive: URL
  let identity: Identity
  private let directory, originals, lock: FileHandle
  var descriptor: Int32 { originals.fileDescriptor }

  private static var unavailable: Failure {
    Failure(L("Disco de edição em uso ou indisponível."))
  }

  init(_ folder: URL, expected: Identity? = nil, exclusive: Bool = false) throws {
    try Task.checkCancellation()
    self.folder = folder
    archive = folder.appendingPathComponent("Originals", isDirectory: true)
    let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    func openHandle(_ parent: Int32, _ path: String, _ extra: Int32) throws -> FileHandle {
      let fd = openat(parent, path, flags | extra)
      guard fd >= 0 else { throw Self.unavailable }
      return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    func node(_ handle: FileHandle) throws -> CopyNode {
      var info = stat()
      guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == geteuid()
      else { throw Self.unavailable }
      return CopyNode(info)
    }
    directory = try openHandle(AT_FDCWD, folder.path, O_DIRECTORY)
    let fd = directory.fileDescriptor
    var fs = statfs()
    guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
      throw Self.unavailable
    }
    lock = try openHandle(fd, "session.lock", exclusive ? O_EXLOCK : O_SHLOCK)
    originals = try openHandle(fd, "Originals", O_DIRECTORY)
    let root = try node(directory)
    let archiveNode = try node(originals)
    let session = try CopyStamp(lock.fileDescriptor)
    let index = try CopyStamp(at: "base.plist", in: fd)
    guard archiveNode.device == root.device, session.node.device == root.device,
      index.node.device == root.device
    else { throw Self.unavailable }
    identity = Identity(folder: root, lock: session.node, archive: archiveNode, index: index)
    guard expected == nil || expected == identity else { throw CopyNode.changed }
    try validate()
  }

  deinit { _ = flock(lock.fileDescriptor, LOCK_UN) }

  func requireDetached() async throws {
    let shadow = folder.appendingPathComponent("writes.shadow", isDirectory: false)
    var state = stat()
    if fstatat(directory.fileDescriptor, "writes.shadow", &state, AT_SYMLINK_NOFOLLOW) == 0 {
      guard state.st_mode & S_IFMT == S_IFREG, state.st_nlink == 1 else {
        throw DiskAttachments.unavailable
      }
      let attached = try await DiskAttachments.current()
      try attached.requireDetached(shadow)
    } else if errno != ENOENT {
      throw DiskAttachments.unavailable
    }
    try validate()
  }

  func validate() throws {
    try Task.checkCancellation()
    var root = stat()
    var content = stat()
    let fd = directory.fileDescriptor
    guard lstat(folder.path, &root) == 0, CopyNode(root) == identity.folder,
      fstatat(fd, "Originals", &content, AT_SYMLINK_NOFOLLOW) == 0,
      CopyNode(content) == identity.archive,
      try CopyStamp(at: "session.lock", in: fd).node == identity.lock,
      try CopyStamp(at: "base.plist", in: fd) == identity.index
    else { throw CopyNode.changed }
  }

  /// Decode just the names and entries, not the full disk extent map.
  func directories(target: String) throws -> ([LocalImage.Directory], Data) {
    struct Index: Decodable {
      struct Image: Decodable { let directories: [LocalImage.Directory] }
      let target: String
      let sealed: Bool?
      let image: Image
    }
    let url = folder.appendingPathComponent("base.plist", isDirectory: false)
    let (index, seal) = try DiskState.readWithSeal(
      Index.self, from: url, maximumBytes: 256 << 20, relativeTo: directory.fileDescriptor,
      allowLegacy: { _ in false })
    try validate()
    guard let seal, index.sealed == true else {
      throw Failure(L("O original não está disponível com integridade verificável neste Mac."))
    }
    guard target == index.target else {
      throw Failure(L("Este disco pertence a outro destino. Restaure a conexão original."))
    }
    return (index.image.directories, seal)
  }
}
