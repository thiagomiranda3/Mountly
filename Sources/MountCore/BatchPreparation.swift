import Foundation

/// A new tree has no transferable data until the journal and all directory
/// identities are bound. Keep it away from the stable resume name until then.
/// A killed preparer can leave an empty skeleton, never a resumable receipt.
struct BatchPreparation {
  private let parent: SelectedDirectory
  private let root: URL
  let path: URL
  let fresh: Bool
  let handle: FileHandle

  #if DEBUG
    enum Step: Sendable, Equatable {
      case created(String)
      case ready
    }
    @TaskLocal static var inspect: (@Sendable (URL, Step) throws -> Void)?
  #endif

  init(
    _ root: URL, selected: LocalCopyFolder?, policy: LocalCopyFolder.WorkspacePolicy = .either
  ) throws {
    try Task.checkCancellation()
    let parent = try selected?.directory ?? SelectedDirectory(root.deletingLastPathComponent())
    try parent.requireParent(of: root)
    self.root = root
    self.parent = parent
    let fd = parent.handle.fileDescriptor
    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    var opened = openat(fd, root.lastPathComponent, flags)
    if opened >= 0 {
      guard policy != .fresh else {
        close(opened)
        throw FolderCopy.conflict(root.lastPathComponent)
      }
      path = root
      fresh = false
    } else {
      guard errno == ENOENT, policy != .existing else {
        throw FolderCopy.conflict(root.lastPathComponent)
      }
      let name = ".Mountly-" + UUID().uuidString + ".preparing"
      path = root.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
      fresh = true
      guard mkdirat(fd, name, 0o700) == 0 else { throw FolderCopy.conflict(name) }
      opened = openat(fd, name, flags)
      guard opened >= 0 else { throw FolderCopy.conflict(name) }
    }
    handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
  }

  func check(_ node: CopyNode) throws {
    try parent.validate()
    var state = stat()
    guard node.device == parent.node.device,
      fstatat(parent.handle.fileDescriptor, path.lastPathComponent, &state, AT_SYMLINK_NOFOLLOW)
        == 0,
      state.st_mode & S_IFMT == S_IFDIR, CopyNode(state) == node
    else { throw FolderCopy.conflict(path.lastPathComponent) }
  }

  func activate(_ node: CopyNode, journal: CopyStamp) throws {
    guard fresh else { return }
    #if DEBUG
      try Self.inspect?(path, .ready)
    #endif
    try Task.checkCancellation()
    try check(node)
    let fd = parent.handle.fileDescriptor
    guard try CopyStamp(at: "progress", in: handle.fileDescriptor) == journal,
      renameatx_np(fd, path.lastPathComponent, fd, root.lastPathComponent, UInt32(RENAME_EXCL)) == 0
    else { throw FolderCopy.conflict(root.lastPathComponent) }
  }

  /// The only file we create during preparation is the journal. Never
  /// traverse unknown names or recursively delete a directory on failure.
  func discard(
    _ node: CopyNode, journal: CopyStamp?, names: [String], nodes: [String: CopyNode]
  ) {
    guard fresh else { return }
    do {
      try check(node)
      let fd = handle.fileDescriptor
      for path in names.prefix(nodes.count).reversed() {
        guard let expected = nodes[path] else { return }
        if path.isEmpty {
          try removeEmpty("contents", under: fd, expected: expected)
        } else {
          let ancestor = path.remoteParent
          guard let owner = nodes[ancestor], let leaf = path.remoteName else { return }
          let parent = try FolderCopy.child(ancestor, in: fd, device: node.device)
          guard try FolderCopy.node(parent) == owner else { return }
          try withExtendedLifetime(parent) {
            try removeEmpty(leaf, under: parent.fileDescriptor, expected: expected)
          }
        }
      }
      try journal?.remove("progress", in: fd)
      try check(node)
      try removeEmpty(path.lastPathComponent, under: parent.handle.fileDescriptor, expected: node)
    } catch {
      // A replacement, new child or uncertain journal stays untouched.
      return
    }
  }

  private func removeEmpty(_ name: String, under fd: Int32, expected: CopyNode) throws {
    var state = stat()
    guard validComponent(name), fstatat(fd, name, &state, AT_SYMLINK_NOFOLLOW) == 0,
      state.st_mode & S_IFMT == S_IFDIR, CopyNode(state) == expected,
      unlinkat(fd, name, AT_REMOVEDIR) == 0
    else { throw CopyNode.changed }
  }
}
