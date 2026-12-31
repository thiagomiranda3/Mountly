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

extension VaultReference {
  /// One canonical encoder for the local filesystem and S3. The caller
  /// supplies relative paths, including every implicit directory.
  struct Inventory {
    private var digest = SHA256()
    private var previous = ""
    private var hasFile = false

    init() {
      digest.update(data: Data("Mountly sealed 1\n".utf8))
    }

    mutating func append(_ path: String, file: (bytes: Int64, hash: Data)? = nil) throws {
      let parts = path.remoteParts
      guard previous.utf8.lexicographicallyPrecedes(path.utf8),
        parts.count <= VaultCatalog.maxDepth, parts.allSatisfy(VaultInventory.encryptedName),
        parts.joined(separator: "/").utf8.elementsEqual(path.utf8)
      else { throw LocalVault.invalid }
      let line: String
      if let file {
        guard file.bytes > 0, file.hash.count == 32 else { throw LocalVault.invalid }
        line = "F \(file.bytes) \(lowerHex(file.hash)) \(path)\n"
        hasFile = true
      } else {
        line = "D \(path)\n"
      }
      digest.update(data: Data(line.utf8))
      previous = path
    }

    func reference() throws -> VaultReference {
      guard hasFile else { throw LocalVault.invalid }
      return try VaultReference("MV1-" + lowerHex(digest.finalize()))
    }
  }
}

extension VaultInventory {
  /// Both the original and a freshly downloaded tree must be identified
  /// by reading the local files through their pinned parent directory.
  func ciphertextReference(
    in folder: LocalCopyFolder, using verification: CopyVerification? = nil,
    remember: (String, Data) -> Void = { _, _ in }
  ) throws -> VaultReference {
    try folder.validate()
    guard root == folder.node, rows.count >= 2 else { throw LocalVault.invalid }
    var signature = VaultReference.Inventory()
    for key in rows.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
      try Task.checkCancellation()
      guard let entry = rows[key] else { throw LocalVault.invalid }
      switch entry.version {
      case .directory:
        try signature.append(key)
      case .file(let stamp):
        let file = try open(key, from: folder.handle)
        let bytes: Data
        if let verification {
          bytes = try verification.digest(file.fileDescriptor, matching: stamp)
        } else {
          bytes = try fileDigest(descriptor: file.fileDescriptor) { try CopyStamp($0) == stamp }
        }
        remember(key, bytes)
        try signature.append(key, file: (stamp.modified.bytes, bytes))
      }
    }
    return try signature.reference()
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
    var hashes = [String: Data]()
    reference = try inventory.ciphertextReference(in: folder) { hashes[$0] = $1 }
    self.url = url
    self.folder = folder
    self.inventory = inventory
    digests = hashes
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
