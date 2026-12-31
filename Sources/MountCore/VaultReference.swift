import CryptoKit
import Foundation

/// A user-held identifier for one encrypted copy. No plaintext paths,
/// password material, filesystem metadata or absolute root enter the ID.
package struct VaultReference: Sendable, Equatable, CustomStringConvertible {
  package let text: String
  package var description: String { "VaultReference" }

  package init(_ input: String) throws {
    let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard code.utf8.count == 68, code.wholeMatch(of: /MV1-[0-9a-f]{64}/) != nil else {
      throw Failure(L("Cole o identificador inteiro, incluindo MV1- no início."))
    }
    text = code
  }

  static var mismatch: Failure {
    Failure(
      L(
        "Este cofre não corresponde ao identificador salvo. Mantenha as duas cópias e confira a versão escolhida."
      ), 412)
  }
}

/// The hashes also bind a future copy to the encrypted bytes that were
/// actually verified. Never retain a decrypting client with this snapshot.
struct VaultCiphertext: Sendable {
  let folder: LocalCopyFolder
  let url: URL
  let inventory: VaultInventory
  let digests: [String: Data]
  let reference: VaultReference

  init(_ url: URL, folder: LocalCopyFolder, inventory: VaultInventory) throws {
    try folder.validate()
    guard inventory.root == folder.node, inventory.rows.count >= 2 else { throw LocalVault.invalid }
    var hashes = [String: Data]()
    var digest = SHA256()
    digest.update(data: Data("Mountly sealed 1\n".utf8))
    for key in inventory.rows.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
      try Task.checkCancellation()
      guard let entry = inventory.rows[key],
        key.remoteParts.allSatisfy(VaultInventory.encryptedName)
      else { throw LocalVault.invalid }
      let line: String
      switch entry.version {
      case .directory:
        line = "D \(key)\n"
      case .file(let stamp):
        let file = try inventory.open(key, from: folder.handle)
        let bytes = try fileDigest(descriptor: file.fileDescriptor) {
          try CopyStamp($0) == stamp
        }
        hashes[key] = bytes
        line = "F \(stamp.modified.bytes) \(lowerHex(bytes)) \(key)\n"
      }
      digest.update(data: Data(line.utf8))
    }
    guard !hashes.isEmpty else { throw LocalVault.invalid }
    self.url = url
    self.folder = folder
    self.inventory = inventory
    digests = hashes
    reference = try VaultReference("MV1-" + lowerHex(digest.finalize()))
    try check()
  }

  func check() throws {
    try Task.checkCancellation()
    try folder.validate()
    let current = try VaultInventory(
      url, at: folder.handle, root: folder.node, kind: .encrypted, allowFinder: true)
    guard current == inventory else { throw LocalVault.invalid }
    try folder.validate()
  }
}

extension LocalVault.Contents {
  func ciphertext() throws -> VaultCiphertext {
    switch self {
    case .file(let item):
      try item.check()
      let folder = item.directory
      let inventory = try VaultInventory(
        item.url, at: folder.handle, root: folder.node, kind: .encrypted, allowFinder: true)
      let snapshot = try VaultCiphertext(item.url, folder: folder, inventory: inventory)
      try item.check()
      return snapshot
    case .collection(let tree):
      try tree.check()
      let snapshot = try VaultCiphertext(tree.url, folder: tree.source, inventory: tree.inventory)
      try tree.check()
      return snapshot
    }
  }
}
