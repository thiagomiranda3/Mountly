import Foundation

extension LocalVault {
  /// A read-only snapshot of a two-object local vault. Reopen the
  /// encrypted configuration only for the lifetime of this operation.
  package struct Opened: Sendable {
    let vault: LocalVault
    let url: URL
    let directory: LocalCopyFolder
    let inventory: VaultWorkspace.Output
    let receipt: VaultReceipt
    let origin: VaultOrigin

    package var name: String { receipt.name }

    func check() throws {
      try Task.checkCancellation()
      try directory.validate()
      guard
        try VaultWorkspace.contents(
          of: url, directory: directory.handle, on: directory.node, count: 2,
          allowFinder: true) == inventory,
        try VaultOrigin(in: directory.handle, files: inventory) == origin
      else { throw LocalVault.invalid }
    }

    func write(_ destination: URL, in parent: LocalCopyFolder, progress: Report) throws {
      try check()
      try parent.requireOutside(url)
      try parent.requireOutside(LocalVault.privateFiles.deletingLastPathComponent())
      let file = try ExportFile(destination, in: parent)
      // Plaintext can never be larger than its encrypted object. The
      // limit applies even if the helper or the local folder changes.
      guard let maximum = inventory.values.map({ $0.modified.bytes }).max(),
        let bound = Int(exactly: maximum), bound > 0
      else { throw LocalVault.invalid }
      try file.publish(requiredBytes: maximum) { out, _ in
        progress(.restoring)
        try check()
        let grant = try StagingSpace.reserve(out.fileDescriptor, minimum: maximum)
        defer { withExtendedLifetime(grant) {} }
        try origin.preserve(on: out.fileDescriptor)
        _ = try vault.configuration.runLocalVault(
          vault.tool, LocalVault.readOptions + ["cat", "vault:" + name],
          files: .init(directory: directory.handle, output: out), limit: bound)
        try StagingSpace.check(out.fileDescriptor)
        try check()
      } verify: { out in
        progress(.checking)
        let digest = try fileDigest(descriptor: out.fileDescriptor) { $0.st_size <= maximum }
        guard lowerHex(digest) == receipt.checksum else { throw LocalVault.invalid }
        progress(.publishing)
        try check()
      }
    }

    package func restore(
      to destination: URL, in parent: LocalCopyFolder,
      progress: @escaping @Sendable (Phase) -> Void
    ) async throws {
      try await RecoveryIO.perform(for: LocalVault.work) {
        try write(destination, in: parent, progress: progress)
      }
    }
  }

  func inspect(_ folder: URL, in directory: LocalCopyFolder) throws -> Opened {
    try Task.checkCancellation()
    try directory.requireParent(of: folder.appendingPathComponent(VaultReceipt.filename))
    let inventory = try VaultWorkspace.contents(
      of: folder, directory: directory.handle, on: directory.node, count: 2,
      allowFinder: true)
    let receipt: VaultReceipt
    do {
      let line = try configuration.runLocalVault(
        tool, Self.readOptions + ["cat", "vault:" + VaultReceipt.filename],
        files: .init(directory: directory.handle), limit: 210)
      receipt = try VaultReceipt(reading: line)
    } catch {
      try Task.checkCancellation()
      throw Failure(
        L("Não foi possível abrir o cofre. Confira a senha e os dois arquivos criptografados."))
    }
    let opened = Opened(
      vault: self, url: folder, directory: directory, inventory: inventory, receipt: receipt,
      origin: try VaultOrigin(in: directory.handle, files: inventory))
    try opened.check()
    return opened
  }

  package static func open(_ url: URL, in parent: LocalCopyFolder, password: String) async throws
    -> Opened
  {
    return try await RecoveryIO.perform(for: work) {
      let vault = try Self(password: password, base: privateFiles)
      return try vault.inspect(url, in: parent)
    }
  }
}
