import Foundation

/// Cross-check rclone's plaintext names against an independent, link-free
/// directory walk. A missing path or a second spelling must never be treated
/// as an empty directory, even if the backend silently skipped an entry.
struct VaultIndex: Sendable {
  struct Row: Decodable {
    let path: String
    let encryptedPath: String
    let isDir: Bool
    let size: Int64
    enum CodingKeys: String, CodingKey {
      case path = "Path"
      case encryptedPath = "EncryptedPath"
      case isDir = "IsDir"
      case size = "Size"
    }
  }
  let catalog: VaultCatalog
  let paths: [String: String]
  let receipt: Data

  init(listing: Data, inventory: VaultInventory, receipt: Data) throws {
    let entries = try JSONDecoder().decode([Row].self, from: listing)
    guard entries.count == inventory.rows.count,
      entries.count <= VaultCatalog.maxEntries + 1
    else { throw LocalVault.invalid }
    var paths = [String: String]()
    var remaining = Set(inventory.rows.keys)
    var items = [VaultCatalog.Item]()
    for row in entries {
      try Task.checkCancellation()
      guard let disk = inventory.rows[row.encryptedPath],
        remaining.remove(row.encryptedPath) != nil,
        disk.name.utf8.elementsEqual((row.encryptedPath.remoteName ?? "").utf8),
        row.isDir == (disk.version.bytes == nil), paths[row.path] == nil
      else { throw LocalVault.invalid }
      paths[row.path] = row.encryptedPath
      if row.path == VaultCatalog.marker {
        guard !row.isDir, row.size == receipt.count else { throw LocalVault.invalid }
      } else {
        if !row.isDir {
          guard let maximum = disk.version.bytes, row.size >= 0, row.size < maximum else {
            throw LocalVault.invalid
          }
        }
        items.append(.init(path: row.path, size: row.isDir ? nil : row.size))
      }
    }
    let catalog = try VaultCatalog(items)
    for (plain, encrypted) in paths {
      let parent = plain.remoteParent
      guard let expected = parent.isEmpty ? "" : paths[parent],
        encrypted.remoteParent.utf8.elementsEqual(expected.utf8)
      else { throw LocalVault.invalid }
    }
    guard remaining.isEmpty, paths[VaultCatalog.marker] != nil,
      catalog.matchesHeader(receipt)
    else { throw LocalVault.invalid }
    self.catalog = catalog
    self.paths = paths
    self.receipt = receipt
  }
}

extension VaultCatalog {
  var header: String { "Mountly collection 1\n\(items.count) \(bytes)\n" }

  func matchesHeader(_ data: Data) -> Bool {
    data.count == header.utf8.count + 65 && data.starts(with: header.utf8)
      && data.last == 10
      && data.dropFirst(header.utf8.count).dropLast().allSatisfy {
        (48...57).contains($0) || (97...102).contains($0)
      }
  }

  var estimate: Int64 {
    // Charge for block rounding, metadata and directories even with many
    // empty files. The volume-wide free-space margin is separate.
    let overhead = Int64(items.count + 1) * 16384 + (1 << 20) + bytes / 1000
    return overhead <= Int64.max - bytes ? bytes + overhead : .max
  }
}

extension LocalVault {
  func encryptedListing(_ folder: FileHandle, limit: Int) throws -> Data {
    try configuration.runLocalVault(
      tool,
      Self.readOptions + [
        "lsjson", "--recursive", "--encrypted", "--no-mimetype", "--no-modtime", "vault:",
      ],
      files: .init(directory: folder), limit: limit)
  }

  func index(_ folder: FileHandle, inventory: VaultInventory) throws -> VaultIndex {
    let files = Helper.WorkingFiles(directory: folder)
    let listing = try encryptedListing(folder, limit: 16 << 20)
    let receipt = try configuration.runLocalVault(
      tool, Self.readOptions + ["cat", "vault:" + VaultCatalog.marker], files: files, limit: 210)
    return try VaultIndex(listing: listing, inventory: inventory, receipt: receipt)
  }
}
