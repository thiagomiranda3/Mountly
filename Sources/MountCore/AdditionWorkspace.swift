import Foundation

/// Kept open while a copy is in flight. All destination names come from
/// the comparison, never from a previous partial transfer.
private struct AdditionDirectory {
  let url: URL
  let handle: FileHandle
  let node: CopyNode
  var fd: Int32 { handle.fileDescriptor }

  init(_ url: URL, expected: CopyNode, local: Bool = false) throws {
    self.url = url
    let flags = O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC
    let opened = Darwin.open(url.path, flags)
    guard opened >= 0 else { throw FolderComparison.changed }
    handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
    node = expected
    var info = stat()
    guard fstat(opened, &info) == 0, CopyNode(info) == node else {
      throw FolderComparison.changed
    }
    if local {
      var volume = statfs()
      guard fstatfs(opened, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
      else { throw Failure(L("Escolha um disco local para a cópia.")) }
    }
  }

  func validate() throws {
    guard let info = try FolderCopy.info(url), info.st_mode & S_IFMT == S_IFDIR,
      CopyNode(info) == node
    else { throw FolderComparison.changed }
  }

  func childNode(_ name: String, privateOnly: Bool = false) throws -> CopyNode {
    var info = stat()
    guard validComponent(name), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
      info.st_mode & S_IFMT == S_IFDIR, info.st_dev == node.device,
      !privateOnly || (info.st_uid == geteuid() && info.st_mode & 0o077 == 0)
    else { throw FolderComparison.changed }
    return CopyNode(info)
  }

  func temporary(_ name: String) throws -> AdditionDirectory {
    try validate()
    guard validComponent(name), mkdirat(fd, name, 0o700) == 0 else {
      throw Failure(L("Não foi possível criar a cópia local."))
    }
    return try Self(
      url.appendingPathComponent(name, isDirectory: true),
      expected: childNode(name, privateOnly: true))
  }

  func removeEmpty(_ child: AdditionDirectory) {
    let name = child.url.lastPathComponent
    guard (try? childNode(name, privateOnly: true)) == child.node else { return }
    _ = unlinkat(fd, name, AT_REMOVEDIR)
  }
}

struct AdditionWorkspace {
  private let root: AdditionDirectory
  private let stage: AdditionDirectory
  private var folders: [String: CopyNode]
  private var files = [Int: CopyStamp]()
  private var lastParent: (name: String, folder: AdditionDirectory)?
  var handle: FileHandle { stage.handle }

  static func validate(_ plan: TransferPreview, at url: URL, bytes: Int64) throws {
    guard let node = plan.targets[""], plan.targets.values.allSatisfy({ $0.device == node.device })
    else { throw FolderComparison.changed }
    _ = try AdditionDirectory(url, expected: node, local: true)
    if let free = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity,
      bytes > Int64(free)
    {
      throw Failure(L("Espaço insuficiente no Mac."), 507)
    }
  }

  init(_ plan: TransferPreview, at url: URL, bytes: Int64) throws {
    try Self.validate(plan, at: url, bytes: bytes)
    guard let node = plan.targets[""] else { throw FolderComparison.changed }
    folders = plan.targets
    root = try AdditionDirectory(url, expected: node, local: true)
    stage = try root.temporary(".Mountly-\(UUID().uuidString).partial")
  }

  func item(_ index: Int) throws -> URL {
    try check()
    return stage.url.appendingPathComponent(String(index), isDirectory: false)
  }

  private func check() throws {
    try root.validate()
    guard try root.childNode(stage.url.lastPathComponent, privateOnly: true) == stage.node
    else { throw FolderComparison.changed }
  }

  func entry() throws -> Entry {
    try check()
    return try ComparisonFolder.localEntry(stage.url)
  }

  mutating func record(_ index: Int, stamp: CopyStamp) throws {
    guard files[index] == nil, try CopyStamp(at: String(index), in: stage.fd) == stamp else {
      throw FolderComparison.changed
    }
    files[index] = stamp
  }

  func verify() throws {
    try check()
    for (index, stamp) in files {
      try Task.checkCancellation()
      guard try CopyStamp(at: String(index), in: stage.fd) == stamp else { throw CopyNode.changed }
    }
  }

  private mutating func folder(_ name: String) throws -> AdditionDirectory {
    if name.isEmpty { return root }
    if let lastParent, lastParent.name.utf8.elementsEqual(name.utf8) {
      try lastParent.folder.validate()
      return lastParent.folder
    }
    guard let expected = folders[name], expected.device == root.node.device else {
      throw FolderComparison.changed
    }
    let current = try AdditionDirectory(
      root.url.appendingPathComponent(name, isDirectory: true), expected: expected)
    lastParent = (name, current)
    return current
  }

  mutating func publish(_ index: Int, _ item: TransferPreview.Item) throws {
    try check()
    let parent = try folder(item.id.remoteParent)
    guard item.action == .create, let name = item.id.remoteName, validComponent(name) else {
      throw FolderComparison.changed
    }
    func move(_ local: String) throws {
      guard
        renameatx_np(
          stage.fd, local, parent.fd, name, UInt32(RENAME_EXCL)) == 0
      else { throw FolderComparison.changed }
    }
    if item.directory {
      // Establish the identity before the folder enters a shared tree.
      // Never adopt a concurrent writer's directory with the same name.
      let child = try stage.temporary("new")
      defer { stage.removeEmpty(child) }
      try move("new")
      guard try parent.childNode(name) == child.node else { throw FolderComparison.changed }
      folders[item.id] = child.node
    } else {
      guard let expected = files[index], try CopyStamp(at: String(index), in: stage.fd) == expected
      else { throw CopyNode.changed }
      try move(String(index))
      files[index] = nil
      let stored = try CopyStamp(at: name, in: parent.fd)
      guard expected.node == stored.node, expected.modified == stored.modified else {
        throw FolderComparison.changed
      }
    }
    try parent.validate()
    try root.validate()
  }

  func clean() {
    // Only retire exact, unpublished files. A changed file, unexpected
    // child or moved workspace must be left for review.
    guard (try? check()) != nil else { return }
    for (index, stamp) in files { try? stamp.remove(String(index), in: stage.fd) }
    root.removeEmpty(stage)
  }
}
