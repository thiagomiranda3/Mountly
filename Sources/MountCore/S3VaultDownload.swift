import Foundation

extension S3VaultCheck {
  /// Save the ciphertext, including the encrypted receipt, without a
  /// password or a second download. The caller chooses an unused name.
  @concurrent package func save(
    on storage: Storage, to target: URL, in parent: LocalCopyFolder, control: DownloadControl,
    observe: (@Sendable (Int64, Int64) -> Void)? = nil
  ) async throws {
    try await RecoveryIO.transfer(for: profileID) {
      try requireSource(storage)
      try control.checkCancelled()
      try parent.requireParent(of: target)
      try parent.requireOutside(LocalVault.privateFiles.deletingLastPathComponent())
      try parent.directory.requireFree(target.lastPathComponent)
      let grant = try StagingSpace.holdDirectory(parent.handle.fileDescriptor, bytes: bytes)
      defer { withExtendedLifetime(grant) {} }
      let tree = try RecoveryTreeStage(target, in: parent, output: .encrypted)
      do {
        try await readContents(on: storage, control: control, saving: tree, observe: observe)
      } catch {
        throw tree.failure(error)
      }
    }
  }
}

extension RecoveryTreeStage {
  func addDirectory(_ path: String) throws {
    guard let name = path.remoteName, VaultInventory.encryptedName(name) else {
      throw LocalVault.invalid
    }
    let (_, folder) = try directory(path.remoteParent)
    guard mkdirat(folder.handle.fileDescriptor, name, 0o700) == 0 else { throw LocalVault.invalid }
    let child = try VaultInventory.open(name, in: folder.handle, folder: true)
    var state = stat()
    guard fstat(child.fileDescriptor, &state) == 0 else { throw LocalVault.invalid }
    try record(
      path, name: name, in: folder, expected: .directory(try CheckedDirectory.Identity(state)))
  }

  func writer(for path: String) throws -> CopyStage.Writer {
    guard let name = path.remoteName, VaultInventory.encryptedName(name) else {
      throw LocalVault.invalid
    }
    let (url, folder) = try directory(path.remoteParent)
    return try CopyStage.Writer(exclusive: url.appendingPathComponent(name), in: folder)
  }

  func record(_ path: String, file: CopyStage.Writer, bytes: Int64) throws {
    guard let name = path.remoteName else { throw LocalVault.invalid }
    let (_, folder) = try directory(path.remoteParent)
    try record(path, name: name, in: folder, expected: .file(try file.seal(size: bytes)))
  }

  func verify(
    expecting reference: VaultReference, using verification: CopyVerification
  ) throws -> VaultInventory {
    let snapshot = try inventory()
    let (_, folder) = try directory("")
    guard try snapshot.ciphertextReference(in: folder, using: verification) == reference else {
      throw VaultReference.mismatch
    }
    return snapshot
  }
}
