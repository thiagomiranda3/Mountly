import Foundation

extension LocalVault {
  package typealias CollectionProgress = @Sendable (Phase, Int, Int) -> Void

  /// Work on a single component in an empty, pinned directory. Never let
  /// the helper create or replace entries in an existing user directory.
  private func collectPart(
    _ part: VaultCatalog.Item, input: FileHandle?, receipt: Data?, scratch: VaultWorkspace,
    into tree: RecoveryTreeStage
  ) throws {
    try Task.checkCancellation()
    try scratch.check()
    let listing = try CheckedDirectory(scratch.url, device: scratch.node.device, maxEntries: 0)
    guard listing.node == scratch.node, try listing.verified().isEmpty else { throw Self.invalid }
    let destination = "vault:" + part.name
    if let receipt {
      guard input == nil, part.path == VaultCatalog.marker else { throw Self.invalid }
      _ = try configuration.runLocalVault(
        tool, Self.options + ["rcat", "--size", String(receipt.count), destination],
        files: .init(directory: scratch.folder), receipt: receipt)
    } else if let input {
      if part.directory {
        _ = try invoke(["mkdir", destination], in: scratch.folder)
      } else {
        _ = try invoke(
          [
            "--immutable", "--ignore-existing", "--no-traverse", "copyto", "/dev/fd/3", destination,
          ],
          in: scratch.folder, source: input)
      }
    } else {
      throw Self.invalid
    }
    try scratch.check()
    let output = try VaultInventory(
      scratch.url, at: scratch.folder, root: scratch.node, kind: .encrypted, allowFinder: false)
    guard output.rows.count == 1, let only = output.rows.first,
      (only.value.version.bytes == nil) == part.directory
    else { throw Self.invalid }
    if let bytes = part.size, let encrypted = only.value.version.bytes {
      guard encrypted > bytes else { throw Self.invalid }
    }
    let file = try output.open(only.key, from: scratch.folder)
    let fd = file.fileDescriptor
    if let input { try VaultOrigin(input.fileDescriptor).preserve(on: fd) }
    try RecoverySync.commit(fd)
    var state = stat()
    guard fstat(fd, &state) == 0 else { throw Self.invalid }
    let expected = try VaultInventory.Version(state, device: scratch.node.device)
    guard expected.node == only.value.version.node, expected.bytes == only.value.version.bytes
    else {
      throw Self.invalid
    }
    let (_, folder) = try tree.directory(part.parent)
    try scratch.check()
    try Task.checkCancellation()
    guard
      renameatx_np(
        scratch.folder.fileDescriptor, only.key, folder.handle.fileDescriptor,
        only.key, UInt32(RENAME_EXCL)) == 0
    else { throw Self.invalid }
    try tree.record(part.path, name: only.key, in: folder, expected: expected)
  }

  private func populate(
    _ tree: RecoveryTreeStage, from source: Selection, progress: CollectionProgress
  ) throws {
    let (root, parent) = try tree.directory("")
    let scratch = try VaultWorkspace(root.appendingPathComponent("Part"), parent: parent)
    var checks = [String: Data]()
    let count = source.count
    var removed = false
    defer { if !removed { _ = scratch.remainingAfterFailure([:]) } }
    for (step, item) in source.catalog.items.enumerated() {
      try Task.checkCancellation()
      try source.directory.validate()
      guard let row = source.inventory.rows[item.path] else { throw Self.invalid }
      let input = try source.inventory.open(item.path, from: source.directory.handle)
      if let bytes = item.size {
        progress(.reading, step, count)
        checks[item.path] = try fileDigest(descriptor: input.fileDescriptor) { $0.st_size == bytes }
        try row.version.check(input.fileDescriptor)
      }
      progress(.encrypting, step, count)
      try collectPart(item, input: input, receipt: nil, scratch: scratch, into: tree)
      try row.version.check(input.fileDescriptor)
      try StagingSpace.check(tree.stage.folder.fileDescriptor)
    }
    try source.check()
    let receipt = try source.catalog.receipt(checks)
    let marker = VaultCatalog.Item(path: VaultCatalog.marker, size: Int64(receipt.count))
    try collectPart(marker, input: nil, receipt: receipt, scratch: scratch, into: tree)
    try scratch.check()
    guard unlinkat(parent.handle.fileDescriptor, scratch.url.lastPathComponent, AT_REMOVEDIR) == 0
    else {
      throw Self.invalid
    }
    removed = true
    progress(.checking, count, count)
    let snapshot = try tree.inventory()
    let index = try index(tree.stage.folder, inventory: snapshot)
    guard index.receipt == receipt, index.catalog.items == source.catalog.items,
      tree.matches(index.paths)
    else { throw Self.invalid }
    let listing = try configuration.runLocalVault(
      tool, Self.options + ["hashsum", "SHA-256", "--download", "vault:"],
      files: .init(directory: tree.stage.folder), limit: 8 << 20)
    try source.catalog.verifyContents(listing, receipt: receipt)
    progress(.publishing, count, count)
    try tree.finish(snapshot) { try source.check() }
  }

  func seal(
    _ source: Selection, to target: URL, in parent: LocalCopyFolder, progress: CollectionProgress
  ) throws {
    guard source.count > 1 || source.files == 0 else { throw Self.invalid }
    try source.check()
    try parent.requireOutside(Self.privateFiles.deletingLastPathComponent())
    try parent.requireParent(of: target)
    for name in source.names {
      try parent.requireOutside(source.root.appendingPathComponent(name))
    }
    try parent.directory.requireFree(target.lastPathComponent)
    let grant = try StagingSpace.holdDirectory(
      parent.handle.fileDescriptor, bytes: source.catalog.estimate)
    defer { withExtendedLifetime(grant) {} }
    let tree = try RecoveryTreeStage(target, in: parent, output: .encrypted)
    do {
      try populate(tree, from: source, progress: progress)
    } catch { throw tree.failure(error) }
  }

  package static func create(
    _ source: Selection, password: String, to target: URL, in parent: LocalCopyFolder,
    progress: @escaping CollectionProgress
  ) async throws {
    try await RecoveryIO.perform(for: work) {
      progress(.preparing, 0, source.count)
      let vault = try Self(password: password, base: privateFiles)
      try vault.seal(source, to: target, in: parent, progress: progress)
    }
  }
}
