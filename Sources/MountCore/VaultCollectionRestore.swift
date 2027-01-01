import Foundation

extension LocalVault {
  package enum Contents: Sendable {
    case file(Opened)
    case collection(Collection)

    package func restore(
      to destination: URL, in parent: LocalCopyFolder,
      expecting expected: VaultReference? = nil, progress: @escaping CollectionProgress
    ) async throws {
      try await RecoveryIO.perform(for: LocalVault.work) {
        if let expected, try ciphertext().reference != expected { throw VaultReference.mismatch }
        switch self {
        case .file(let one):
          try one.write(destination, in: parent) { progress($0, 0, 1) }
        case .collection(let many):
          try many.restore(to: destination, in: parent, progress: progress)
        }
      }
    }
  }

  package struct Collection: Sendable {
    let vault: LocalVault
    let url: URL
    let source: LocalCopyFolder
    let inventory: VaultInventory
    let index: VaultIndex
    let origin: VaultOrigin
    package var count: Int { index.catalog.items.count }
    package var bytes: Int64 { index.catalog.bytes }

    func check() throws {
      try Task.checkCancellation()
      try source.validate()
      let latest = try VaultInventory(
        url, at: source.handle, root: source.node, kind: .encrypted, allowFinder: true)
      guard inventory == latest, try VaultOrigin(source.handle.fileDescriptor) == origin else {
        throw LocalVault.invalid
      }
      try source.validate()
    }

    func restore(
      to destination: URL, in parent: LocalCopyFolder, progress: CollectionProgress
    ) throws {
      try check()
      try parent.requireOutside(url)
      try parent.requireOutside(LocalVault.privateFiles.deletingLastPathComponent())
      try parent.requireParent(of: destination)
      try parent.directory.requireFree(destination.lastPathComponent)
      let grant = try StagingSpace.holdDirectory(
        parent.handle.fileDescriptor, bytes: index.catalog.estimate)
      defer { withExtendedLifetime(grant) {} }
      let tree = try RecoveryTreeStage(destination, in: parent, output: .restored)
      do {
        for (step, item) in index.catalog.items.enumerated() {
          try Task.checkCancellation()
          progress(.restoring, step, count)
          try extract(item, into: tree)
        }
        let restored = try tree.inventory()
        var checks = [String: Data]()
        for (step, item) in index.catalog.items.enumerated() {
          try Task.checkCancellation()
          guard let expected = item.size else { continue }
          progress(.checking, step, count)
          let file = try restored.open(item.path, from: tree.stage.folder)
          checks[item.path] = try fileDigest(descriptor: file.fileDescriptor) {
            $0.st_size == expected
          }
        }
        guard try index.catalog.receipt(checks) == index.receipt else { throw LocalVault.invalid }
        progress(.publishing, count, count)
        try tree.finish(restored) { try check() }
      } catch { throw tree.failure(error) }
    }

    private func extract(_ item: VaultCatalog.Item, into tree: RecoveryTreeStage) throws {
      try source.validate()
      guard let encrypted = index.paths[item.path], let row = inventory.rows[encrypted] else {
        throw LocalVault.invalid
      }
      // A downloaded folder may carry the only quarantine record in its
      // branch. Propagate it to every descendant, without marking siblings.
      var provenance = origin
      let input = try inventory.open(encrypted, from: source.handle) { fd in
        provenance = try VaultOrigin(fd).inheriting(provenance)
      }
      let (location, folder) = try tree.directory(item.parent)
      let expected: VaultInventory.Version
      if let bytes = item.size {
        let directory = try inventory.open(encrypted.remoteParent, from: source.handle)
        let file = try ExportFile(location.appendingPathComponent(item.name), in: folder)
        var written: CopyStamp?
        try file.publish(requiredBytes: bytes) { output, _ in
          try provenance.preserve(on: output.fileDescriptor)
          _ = try vault.configuration.runLocalVault(
            vault.tool, LocalVault.readOptions + ["cat", "vault:" + item.name],
            files: .init(directory: directory, output: output), limit: max(1, Int(bytes)))
          try StagingSpace.check(output.fileDescriptor)
          try row.version.check(input.fileDescriptor)
        } verify: { file in
          let stamp = try CopyStamp(file.fileDescriptor)
          guard stamp.modified.bytes == bytes, try VaultOrigin(file.fileDescriptor) == provenance
          else {
            throw LocalVault.invalid
          }
          written = stamp
        }
        guard let written else { throw LocalVault.invalid }
        expected = .file(written)
      } else {
        let parent = folder.handle.fileDescriptor
        guard mkdirat(parent, item.name, 0o700) == 0 else { throw LocalVault.invalid }
        let directory = try VaultInventory.open(item.name, in: folder.handle, folder: true)
        try provenance.preserve(on: directory.fileDescriptor)
        var state = stat()
        guard fstat(directory.fileDescriptor, &state) == 0 else { throw LocalVault.invalid }
        expected = .directory(try CheckedDirectory.Identity(state))
      }
      try tree.record(item.path, name: item.name, in: folder, expected: expected)
      try row.version.check(input.fileDescriptor)
    }
  }

  func inspectContents(_ url: URL, in source: LocalCopyFolder) throws -> Contents {
    try source.requireParent(of: url.appendingPathComponent(VaultCatalog.marker))
    let inventory = try VaultInventory(
      url, at: source.handle, root: source.node, kind: .encrypted, allowFinder: true)
    // The original format always has exactly two files at the root.
    // A collection includes a directory or at least two files plus its receipt.
    if inventory.rows.count == 2 && inventory.rows.values.allSatisfy({ $0.version.bytes != nil }) {
      return .file(try inspect(url, in: source))
    }
    let details: VaultIndex
    do { details = try index(source.handle, inventory: inventory) } catch {
      try Task.checkCancellation()
      throw Failure(
        L("Não foi possível abrir o cofre. Confira a senha e mantenha a pasta inteira."))
    }
    let value = Collection(
      vault: self, url: url, source: source, inventory: inventory, index: details,
      origin: try VaultOrigin(source.handle.fileDescriptor))
    try value.check()
    return .collection(value)
  }

  package static func contents(_ url: URL, in parent: LocalCopyFolder, password: String)
    async throws -> Contents
  {
    try await RecoveryIO.perform(for: work) {
      let vault = try Self(password: password, base: privateFiles)
      return try vault.inspectContents(url, in: parent)
    }
  }
}
