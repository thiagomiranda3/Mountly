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
    return try assemble { path in
      guard let sum = checks[path], sum.count == 32 else { throw LocalVault.invalid }
      return lowerHex(sum)
    }
  }

  private func assemble(_ checksum: (String) throws -> String) throws -> Data {
    var digest = SHA256()
    for item in items {
      try Task.checkCancellation()
      let line: String
      if let size = item.size {
        line = "F \(size) \(try checksum(item.path)) \(item.path)\n"
      } else {
        line = "D \(item.path)\n"
      }
      digest.update(data: Data(line.utf8))
    }
    return Data(
      "\(header)\(lowerHex(digest.finalize()))\n".utf8)
  }

  /// Rebuild a receipt from a bounded independent read of every file,
  /// including the encrypted receipt. The index supplies directory rows
  /// and sizes. The checksum listing supplies file contents, never paths
  /// to open. Invalid UTF-8, aliases and duplicate records all fail closed.
  func verifyContents(_ listing: Data, receipt: Data) throws {
    guard listing.last == 10, listing.count <= 8 << 20, matchesHeader(receipt) else {
      throw LocalVault.invalid
    }
    var entries = [Data: String]()
    var start = listing.startIndex
    for end in listing.indices where listing[end] == 10 {
      try Task.checkCancellation()
      let row = listing[start..<end]
      guard entries.count <= files, (67...1089).contains(row.count),
        row.dropFirst(64).starts(with: [32, 32]),
        row.prefix(64).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        entries.updateValue(
          String(decoding: row.prefix(64), as: UTF8.self),
          forKey: Data(row.dropFirst(66))) == nil
      else { throw LocalVault.invalid }
      start = end + 1
    }
    let marker = entries.removeValue(forKey: Data(Self.marker.utf8))
    guard marker == lowerHex(SHA256.hash(data: receipt)), entries.count == files else {
      throw LocalVault.invalid
    }
    let computed = try assemble { path in
      guard let sum = entries.removeValue(forKey: Data(path.utf8)) else {
        throw LocalVault.invalid
      }
      return sum
    }
    guard entries.isEmpty, computed == receipt else { throw LocalVault.invalid }
  }
}
