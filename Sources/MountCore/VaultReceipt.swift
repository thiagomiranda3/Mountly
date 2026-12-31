import CryptoKit
import Foundation

/// A standard SHA-256 checksum file. Stored *inside* the encrypted folder.
/// Require the original name as well as the digest, even for empty files.
struct VaultReceipt: Sendable {
  static let filename = "Mountly.sha256"
  let name: String
  let checksum: String

  static func check(_ name: String) throws {
    guard validComponent(name), name.utf8.count <= 143,
      name.caseInsensitiveCompare(filename) != .orderedSame,
      name != ".DS_Store", !name.contains("\\"),
      name.rangeOfCharacter(from: .newlines) == nil
    else {
      throw Failure(
        L(
          "Use outro nome para o arquivo. O cofre aceita nomes de até 143 bytes e reserva Mountly.sha256 para conferência."
        ))
    }
  }

  init(name: String, digest: Data) throws {
    try Self.check(name)
    guard digest.count == 32 else { throw LocalVault.invalid }
    self.name = name
    checksum = lowerHex(digest)
  }

  init(reading data: Data) throws {
    guard (68...210).contains(data.count), data.last == 10,
      data.prefix(64).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
      data.dropFirst(64).prefix(2).elementsEqual([32, 32]),
      let name = String(data: data.dropFirst(66).dropLast(), encoding: .utf8)
    else { throw LocalVault.invalid }
    try Self.check(name)
    self.name = name
    checksum = String(decoding: data.prefix(64), as: UTF8.self)
  }

  var bytes: Data { Data((checksum + "  " + name + "\n").utf8) }

  /// Match exactly two encrypted entries independently read by rclone.
  func verify(_ listing: Data) throws {
    let check = Data((lowerHex(SHA256.hash(data: bytes)) + "  " + Self.filename + "\n").utf8)
    guard listing == bytes + check || listing == check + bytes else { throw LocalVault.invalid }
  }
}
