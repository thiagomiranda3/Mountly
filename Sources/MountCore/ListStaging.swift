import Foundation

/// ListStaging is the only download workspace promoted by renaming a
/// whole directory. A name alone is never proof that a folder is ours.
enum ListStaging {
  private static let markName = "io.github.thiagomiranda3.Mountly.list-staging"
  private static func proof(_ source: SelectedDirectory, _ parent: SelectedDirectory) -> Data {
    let a = parent.node
    let b = source.node
    return Data("v1/\(a.inode)/\(a.birth)/\(a.nanos)/\(b.inode)/\(b.birth)/\(b.nanos)".utf8)
  }

  static func mark(_ source: SelectedDirectory, parent: SelectedDirectory) throws {
    guard parent.node.device == source.node.device,
      proof(source, parent).withUnsafeBytes({
        fsetxattr(source.handle.fileDescriptor, markName, $0.baseAddress, $0.count, 0, XATTR_CREATE)
      }) == 0
    else { throw CopyNode.changed }
  }

  /// Disarm startup cleanup before the rename. If publication fails,
  /// the current operation can clean up through its original descriptors.
  static func disarm(_ source: SelectedDirectory) throws {
    guard fremovexattr(source.handle.fileDescriptor, markName, 0) == 0 else {
      throw CopyNode.changed
    }
  }

  static func recover(_ folder: URL, anchor: CopyNode) {
    guard folder.lastPathComponent == "ListStaging",
      let parent = try? SelectedDirectory(folder.deletingLastPathComponent(), owned: true),
      parent.node == anchor,
      let source = try? SelectedDirectory(folder, owned: true)
    else { return }
    let expected = proof(source, parent)
    var bytes = Data(count: expected.count)
    let size = bytes.withUnsafeMutableBytes {
      fgetxattr(source.handle.fileDescriptor, markName, $0.baseAddress, $0.count, 0, 0)
    }
    guard size == expected.count, bytes == expected else { return }
    try? discard(folder, parent: parent, source: source)
  }

  private static func recognized(_ name: String) -> Bool {
    if name == OfflineInbox.index { return true }
    let base = name.hasSuffix(".blocks") ? name.dropLast(7) : name[...]
    if base.utf8.count == 64,
      base.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    {
      return true
    }
    for (prefix, suffix) in [(".Mountly-", ".partial"), (".state-", ""), ("", "")] {
      guard name.utf8.count == prefix.utf8.count + 36 + suffix.utf8.count,
        name.hasPrefix(prefix), name.hasSuffix(suffix)
      else { continue }
      let id = String(name.dropFirst(prefix.count).dropLast(suffix.count))
      if UUID(uuidString: id)?.uuidString == id { return true }
    }
    return false
  }

  /// Finish a bounded cleanup even in a cancelled task. Inspect every
  /// member before retiring any of them. Never recurse or follow a link.
  static func discard(
    _ folder: URL, parent: SelectedDirectory, source: SelectedDirectory,
    completed: [OfflinePreload.Staged] = [], manifest: CopyStamp? = nil
  ) throws {
    try parent.requireParent(of: folder)
    try source.validate()
    let dir = parent.handle.fileDescriptor
    let fd = source.handle.fileDescriptor
    let leaf = folder.lastPathComponent
    var info = stat()
    guard source.node.device == parent.node.device,
      fstatat(dir, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
      CopyNode(info) == source.node
    else { throw CopyNode.changed }
    let before = try CheckedDirectory.Identity(info)
    let list = openat(fd, ".", O_DIRECTORY | O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard list >= 0 else { throw CopyNode.changed }
    guard let stream = fdopendir(list) else {
      close(list)
      throw CopyNode.changed
    }
    defer { closedir(stream) }
    var expected = [String: CopyStamp]()
    for item in completed {
      expected[item.name] = item.stamp
      expected[item.name + ".blocks"] = item.blocks
    }
    expected[OfflineInbox.index] = manifest
    var stamps = [String: CopyStamp]()
    try CheckedDirectory.readNames(in: stream, cancellable: false) { name, _ in
      guard stamps.count < 2 * ListPreparation.fileLimit + 2, recognized(name),
        stamps[name] == nil
      else { throw CopyNode.changed }
      let stamp = try CopyStamp(at: name, in: fd)
      guard stamp.node.device == source.node.device,
        expected[name] == nil || expected[name] == stamp
      else { throw CopyNode.changed }
      stamps[name] = stamp
      return true
    }
    guard fstat(fd, &info) == 0, try CheckedDirectory.Identity(info) == before else {
      throw CopyNode.changed
    }
    try source.validate()
    for (name, stamp) in stamps { try stamp.remove(name, in: fd) }
    guard fstatat(dir, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
      CopyNode(info) == source.node, unlinkat(dir, leaf, AT_REMOVEDIR) == 0
    else {
      throw CopyNode.changed
    }
  }
}
