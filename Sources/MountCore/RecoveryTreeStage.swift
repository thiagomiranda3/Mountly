import Foundation

/// Used by one recovery task at a time. No existing tree is ever a
/// destination. The workspace becomes visible in one exclusive rename.
final class RecoveryTreeStage {
  private struct Placed {
    let diskPath: String
    let version: VaultInventory.Version
  }
  let stage: VaultWorkspace
  private let encrypted: Bool
  private var known = [String: Placed]()
  private var order = [String]()
  private var published = false

  enum Output { case encrypted, restored, document }

  init(_ target: URL, in parent: LocalCopyFolder, output: Output) throws {
    encrypted = output == .encrypted
    stage = try VaultWorkspace(
      target, parent: parent, purpose: output == .document ? .document : .vault)
  }

  func directory(_ path: String) throws -> (URL, LocalCopyFolder) {
    try stage.check()
    let url: URL
    let node: CopyNode
    if path.isEmpty {
      url = stage.url
      node = stage.node
    } else {
      guard let placed = known[path], placed.version.bytes == nil else { throw LocalVault.invalid }
      url = stage.url.appendingPathComponent(placed.diskPath, isDirectory: true)
      node = placed.version.node
    }
    let selected = try SelectedDirectory(url, owned: true)
    guard selected.node == node else { throw LocalVault.invalid }
    return (url, LocalCopyFolder(directory: selected, volumePath: stage.parent.volumePath))
  }

  /// Bind the actual post-rename stamp to the descriptor just written.
  func record(
    _ path: String, name: String, in folder: LocalCopyFolder, expected: VaultInventory.Version
  ) throws {
    try folder.validate()
    let parent = path.remoteParent
    guard known[path] == nil, validComponent(name),
      let prefix = parent.isEmpty ? "" : known[parent]?.diskPath
    else { throw LocalVault.invalid }
    var state = stat()
    guard fstatat(folder.handle.fileDescriptor, name, &state, AT_SYMLINK_NOFOLLOW) == 0 else {
      throw LocalVault.invalid
    }
    let current = try VaultInventory.Version(state, device: stage.node.device)
    guard current.node == expected.node, current.bytes == expected.bytes else {
      throw LocalVault.invalid
    }
    if case (.file(let after), .file(let before)) = (current, expected) {
      guard before.modified == after.modified else { throw LocalVault.invalid }
    }
    known[path] = Placed(diskPath: prefix.appendingRemote(name), version: current)
    order.append(path)
  }

  func inventory() throws -> VaultInventory {
    try stage.check()
    let result = try VaultInventory(
      stage.url, at: stage.folder, root: stage.node, kind: encrypted ? .encrypted : .restored,
      allowFinder: false)
    guard result.rows.count == known.count else { throw LocalVault.invalid }
    for placed in known.values {
      guard let now = result.rows[placed.diskPath]?.version,
        now.node == placed.version.node, now.bytes == placed.version.bytes,
        now.bytes == nil || now == placed.version
      else { throw LocalVault.invalid }
    }
    try stage.check()
    return result
  }

  func matches(_ paths: [String: String]) -> Bool {
    paths.count == known.count
      && paths.allSatisfy {
        known[$0.key]?.diskPath.utf8.elementsEqual($0.value.utf8) == true
      }
  }

  func finish(
    _ snapshot: VaultInventory, beforeInstall: () throws -> Void = {}, validate: () throws -> Void
  ) throws {
    for path in order.reversed() where known[path]?.version.bytes == nil {
      try Task.checkCancellation()
      let (_, folder) = try directory(path)
      try RecoverySync.commit(folder.handle.fileDescriptor)
    }
    try RecoverySync.commit(stage.folder.fileDescriptor)
    try validate()
    guard try inventory() == snapshot else { throw LocalVault.invalid }
    try Task.checkCancellation()
    try beforeInstall()
    try LocalCopyFolder.install(
      stage.url.lastPathComponent, from: stage.parent.handle.fileDescriptor, to: stage.target,
      parent: stage.parent, failure: Failure(L("Escolha um nome novo para a cópia.")))
    published = true
    do {
      // Never attempt to undo an exchange after users can see its result.
      try RecoverySync.commit(stage.parent.handle.fileDescriptor)
      try stage.check(at: stage.target)
      try confirmPublished(snapshot)
      try stage.check(at: stage.target)
    } catch {
      throw Failure(
        L(
          "A pasta foi publicada, mas não foi possível confirmar a gravação. Guarde o original e confira o destino."
        ))
    }
  }

  private func confirmPublished(_ snapshot: VaultInventory) throws {
    // No cancellation checks after publication. Reopen every component
    // through the pinned parent and reject a swapped directory or file.
    func verify(_ path: String) throws -> FileHandle {
      if path.isEmpty { return stage.folder }
      guard let row = snapshot.rows[path] else { throw LocalVault.invalid }
      let parent = try verify(path.remoteParent)
      let handle = try VaultInventory.open(row.name, in: parent, folder: row.version.bytes == nil)
      try row.version.check(handle.fileDescriptor)
      return handle
    }
    for key in snapshot.rows.keys { _ = try verify(key) }
  }

  func failure(_ error: Error) -> Error {
    guard !published else { return error }
    // Remove only entries that still belong to this operation. Never
    // recursively remove an unfamiliar child, even on cancellation.
    for path in order.reversed() {
      guard let item = known[path], let name = item.diskPath.remoteName,
        let (_, folder) = try? directory(path.remoteParent)
      else { continue }
      let fd = folder.handle.fileDescriptor
      switch item.version {
      case .file(let stamp): try? stamp.remove(name, in: fd)
      case .directory(let identity):
        var state = stat()
        if fstatat(fd, name, &state, AT_SYMLINK_NOFOLLOW) == 0,
          state.st_mode & S_IFMT == S_IFDIR, CopyNode(state) == identity.node
        {
          _ = unlinkat(fd, name, AT_REMOVEDIR)
        }
      }
    }
    if let remaining = stage.remainingAfterFailure([:]) {
      return LocalVault.Incomplete(folder: remaining)
    }
    return error
  }
}
