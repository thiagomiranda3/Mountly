import Foundation

/// A new vault is always built in a fresh, private sibling directory.
/// No generic rclone operation is allowed near an existing vault.
struct VaultWorkspace {
  let url: URL
  let target: URL
  let parent: LocalCopyFolder
  let folder: FileHandle
  let node: CopyNode

  enum Purpose: String { case vault, document }

  init(_ target: URL, parent: LocalCopyFolder, purpose: Purpose = .vault) throws {
    self.parent = parent
    self.target = target
    try parent.requireParent(of: target)
    try parent.directory.requireFree(target.lastPathComponent)
    url = target.deletingLastPathComponent().appendingPathComponent(
      ".Mountly-\(UUID().uuidString).\(purpose.rawValue).noindex", isDirectory: true)
    let (fd, _) = try LocalCopyFolder.workspace(
      url, parent: parent, policy: .fresh, failure: LocalVault.invalid)
    folder = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var state = stat()
    guard fstat(fd, &state) == 0 else { throw LocalVault.invalid }
    node = CopyNode(state)
    try check()
    guard try names().isEmpty else { throw LocalVault.invalid }
  }

  private func names() throws -> [String] {
    try CheckedDirectory(url, device: node.device, maxEntries: 2).verified()
  }

  func check() throws { try check(at: url) }

  func check(at location: URL) throws {
    try parent.requireParent(of: location)
    var info = stat()
    func ownsDirectory() -> Bool {
      info.st_uid == geteuid() && info.st_mode & S_IFMT == S_IFDIR
        && info.st_mode & 0o077 == 0 && info.st_dev == parent.node.device && CopyNode(info) == node
    }
    guard fstat(folder.fileDescriptor, &info) == 0, ownsDirectory(),
      fstatat(parent.handle.fileDescriptor, location.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW)
        == 0,
      ownsDirectory()
    else { throw LocalVault.invalid }
  }

  typealias Output = [String: CopyStamp]

  func output(count: Int) throws -> Output {
    try check()
    return try Self.contents(of: url, directory: folder, on: node, count: count)
  }

  static func contents(
    of url: URL, directory folder: FileHandle, on node: CopyNode, count: Int,
    allowFinder: Bool = false
  ) throws -> Output {
    let scan = try CheckedDirectory(url, device: node.device, maxEntries: allowFinder ? 3 : 2)
    guard scan.node == node else { throw LocalVault.invalid }
    let listing = try scan.verified()
    if allowFinder && listing.contains(".DS_Store") {
      let finder = try CopyStamp(at: ".DS_Store", in: folder.fileDescriptor)
      guard finder.node.device == node.device else { throw LocalVault.invalid }
    }
    let names = listing.filter { !allowFinder || $0 != ".DS_Store" }
    guard names.count == count else { throw LocalVault.invalid }
    var result = Output()
    for name in names {
      guard VaultInventory.encryptedName(name) else { throw LocalVault.invalid }
      let stamp = try CopyStamp(at: name, in: folder.fileDescriptor)
      guard stamp.node.device == node.device, stamp.modified.bytes > 0 else {
        throw LocalVault.invalid
      }
      result[name] = stamp
    }
    return result
  }

  func publish(_ output: Output, validate: () throws -> Void) throws {
    try check()
    for (name, stamp) in output {
      let fd = openat(
        folder.fileDescriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { throw LocalVault.invalid }
      defer { close(fd) }
      guard try CopyStamp(fd) == stamp else { throw LocalVault.invalid }
      try RecoverySync.commit(fd)
    }
    try RecoverySync.commit(folder.fileDescriptor)
    try validate()
    guard try self.output(count: 2) == output else { throw LocalVault.invalid }
    try Task.checkCancellation()
    try LocalCopyFolder.install(
      url.lastPathComponent, from: parent.handle.fileDescriptor, to: target,
      parent: parent, failure: Failure(L("Escolha um nome novo para a cópia.")))
    do {
      // Publication is now irreversible. Check the visible directory and
      // both entries even if a cancel arrived during the atomic rename.
      try RecoverySync.commit(parent.handle.fileDescriptor)
      try check(at: target)
      for (name, stamp) in output {
        guard try CopyStamp(at: name, in: folder.fileDescriptor) == stamp else {
          throw LocalVault.invalid
        }
      }
      try check(at: target)
    } catch {
      throw Failure(
        L(
          "A pasta foi publicada, mas não foi possível confirmar a gravação. Guarde o original e confira o destino."
        ))
    }
  }

  /// Never remove an unknown partial or anything supplied by another writer.
  func remainingAfterFailure(_ owned: Output) -> URL? {
    guard (try? check()) != nil else { return nil }
    for (name, stamp) in owned { try? stamp.remove(name, in: folder.fileDescriptor) }
    guard (try? check()) != nil,
      unlinkat(parent.handle.fileDescriptor, url.lastPathComponent, AT_REMOVEDIR) != 0,
      (try? check()) != nil
    else { return nil }
    return url
  }
}
