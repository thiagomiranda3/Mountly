import Foundation

extension LocalVault {
  /// Only the bounded checksum listing crosses the pipe. No plaintext
  /// output path, destination directory or disk space reservation is used.
  fileprivate func checksums(in source: LocalCopyFolder, limit: Int) throws -> Data {
    try Task.checkCancellation()
    let lines = try configuration.runLocalVault(
      tool, Self.readOptions + ["hashsum", "SHA-256", "--download", "vault:"],
      files: .init(directory: source.handle), limit: limit)
    try Task.checkCancellation()
    return lines
  }

  package struct Check: Sendable, Equatable {
    package let files: Int
    package let folders: Int
  }
}

extension LocalVault.Contents {
  /// Use the same per-vault lane as creation and restoration. Revalidate
  /// the entire encrypted inventory after reading the last byte, including
  /// empty directories and the receipt itself.
  package func verify() async throws -> LocalVault.Check {
    try await RecoveryIO.perform(for: LocalVault.work) {
      switch self {
      case .file(let item):
        try item.check()
        let data = try item.vault.checksums(in: item.directory, limit: 512)
        try item.receipt.verify(data)
        try item.check()
        return LocalVault.Check(files: 1, folders: 0)
      case .collection(let tree):
        try tree.check()
        let listing = try tree.vault.checksums(in: tree.source, limit: 8 << 20)
        let catalog = tree.index.catalog
        try catalog.verifyContents(listing, receipt: tree.index.receipt)
        try tree.check()
        return LocalVault.Check(files: catalog.files, folders: tree.count - catalog.files)
      }
    }
  }
}
