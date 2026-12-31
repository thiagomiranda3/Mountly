import CryptoKit
import Foundation

/// A collection uses native crypt paths. Only the small receipt is special.
/// The digest covers directory names (including empty directories), exact
/// file paths, lengths and the independently checked contents of each file.
struct VaultCatalog: Sendable {
  static let marker = "Mountly.collection"
  static let maxEntries = 4096
  static let maxDepth = 32
  static let maxNameBytes = 143
  static var limit: Failure {
    Failure(
      L(
        "O cofre aceita até 4.096 itens, 32 níveis e nomes de até 143 bytes. Divida a seleção ou revise os nomes."
      ))
  }
  struct Item: Equatable, Sendable {
    let path: String
    let size: Int64?
    var directory: Bool { size == nil }
    var parent: String { path.remoteParent }
    var name: String { path.remoteName ?? "" }
  }
  let items: [Item]
  let bytes: Int64
  let files: Int

  static func components(_ path: String) throws -> [String] {
    let names = path.remoteParts
    guard !names.isEmpty, names.count <= maxDepth, path.utf8.count <= 1023,
      names.joined(separator: "/").utf8.elementsEqual(path.utf8),
      path.utf8.elementsEqual(path.precomposedStringWithCanonicalMapping.utf8)
    else { throw limit }
    for name in names {
      guard validComponent(name), name.utf8.count <= maxNameBytes,
        !name.utf8.contains(92), !name.utf8.contains(58),
        TransferPreview.folded(name) != ".ds_store",
        name.rangeOfCharacter(from: .newlines) == nil
      else { throw limit }
    }
    return names
  }

  init(_ input: [Item]) throws {
    guard (1...Self.maxEntries).contains(input.count) else { throw Self.limit }
    var names = Set<String>()
    names.insert(TransferPreview.folded(Self.marker))
    var folders: Set<String> = [""]
    var total: Int64 = 0
    var fileCount = 0
    let sorted = input.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    for item in sorted {
      try Task.checkCancellation()
      _ = try Self.components(item.path)
      guard folders.contains(item.parent), names.insert(TransferPreview.folded(item.path)).inserted
      else {
        throw Failure(
          L(
            "Há nomes repetidos ou reservados na seleção. Confira as pastas antes de criar o cofre."
          ))
      }
      if let size = item.size {
        guard size >= 0, size <= Int64.max - total else { throw LocalVault.invalid }
        total += size
        fileCount += 1
      } else {
        folders.insert(item.path)
      }
    }
    items = sorted
    bytes = total
    files = fileCount
  }

  func receipt(_ checks: [String: Data]) throws -> Data {
    guard checks.count == files else { throw LocalVault.invalid }
    var digest = SHA256()
    for item in items {
      try Task.checkCancellation()
      let line: String
      if let size = item.size {
        guard let sum = checks[item.path], sum.count == 32 else { throw LocalVault.invalid }
        line = "F \(size) \(lowerHex(sum)) \(item.path)\n"
      } else {
        line = "D \(item.path)\n"
      }
      digest.update(data: Data(line.utf8))
    }
    return Data(
      "\(header)\(lowerHex(digest.finalize()))\n".utf8)
  }

  /// Parse a bounded rclone SHA-256 listing by comparing with the complete
  /// set of expected records. Any extra line, duplicate or omission fails.
  func verify(_ listing: Data, checks: [String: Data], receipt: Data) throws {
    guard listing.last == 10, checks.count == files else { throw LocalVault.invalid }
    var expected = Set<Data>()
    for item in items where !item.directory {
      try Task.checkCancellation()
      guard let sum = checks[item.path], sum.count == 32 else { throw LocalVault.invalid }
      expected.insert(Data("\(lowerHex(sum))  \(item.path)".utf8))
    }
    expected.insert(Data("\(lowerHex(SHA256.hash(data: receipt)))  \(Self.marker)".utf8))
    var start = listing.startIndex
    for end in listing.indices where listing[end] == 10 {
      guard expected.remove(listing[start..<end]) != nil else { throw LocalVault.invalid }
      start = end + 1
    }
    guard expected.isEmpty else { throw LocalVault.invalid }
  }
}
