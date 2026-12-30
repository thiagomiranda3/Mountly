import CryptoKit
import Foundation

/// A negative filter for a small archive. The prefix is never a file
/// identifier. Every possible match still uses the complete digest name.
struct SparseOriginalNames {
  let files: [String]
  private let prefixes: Set<UInt64>

  init?(archive: URL, entries: Int) throws {
    guard entries >= 512 else { return nil }
    try Task.checkCancellation()
    let limit = min(512, entries / 32)
    guard let names = try? CheckedDirectory(archive, maxEntries: limit).verified() else {
      try Task.checkCancellation()
      return nil
    }
    var files = [String]()
    var prefixes = Set<UInt64>()
    for name in names where !name.hasSuffix(".blocks") {
      try Task.checkCancellation()
      guard name.utf8.count == 64,
        name.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        let prefix = UInt64(name.prefix(16), radix: 16)
      else { return nil }
      prefixes.insert(prefix)
      files.append(name)
    }
    self.files = files
    self.prefixes = prefixes
  }

  func candidate(_ path: String) -> String? {
    guard !prefixes.isEmpty else { return nil }
    let hash = EditSession.savedIdentifier(path)
    let prefix = hash.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
    guard prefixes.contains(prefix) else { return nil }
    return lowerHex(hash)
  }
}

extension OfflineInventory {
  /// With only a few originals on this Mac, avoid a failed lookup for
  /// every other file in the remote index. This estimate can only report
  /// bytes still needed. A ready disk always passes the ordinary scan.
  func sparseTotals() throws -> Totals? {
    var state = stat()
    guard originals.count >= 512, lstat(archive.path, &state) == 0,
      let names = try SparseOriginalNames(archive: archive, entries: originals.count)
    else { return nil }
    return try CheckedDirectory.withDirectory(archive, initial: state) { handle in
      var stored = [String: CopyStamp](minimumCapacity: names.files.count)
      var sizes = Set<Int64>()
      for name in names.files {
        try Task.checkCancellation()
        guard let stamp = try? CopyStamp(at: name, in: handle), stamp.modified.bytes > 0
        else { return nil }
        stored[name] = stamp
        sizes.insert(stamp.modified.bytes)
      }
      var totals = Totals()
      var remaining = stored
      for (path, entry) in originals {
        try Task.checkCancellation()
        guard !entry.directory, entry.size != 0 else { continue }
        // Size can only rule out a candidate. Every stored original must
        // have the exact expected name and size or we start over.
        if !remaining.isEmpty && sizes.contains(entry.size),
          let key = names.candidate(path), let stamp = remaining.removeValue(forKey: key)
        {
          guard stamp.modified.bytes == entry.size else { return nil }
          try totals.add(entry.size, present: true)
        } else {
          guard revisions.isEmpty || revisions[path] == nil else { return nil }
          try totals.add(entry.size, present: false)
        }
      }
      guard remaining.isEmpty, totals.count > 0 else { return nil }
      for (name, stamp) in stored {
        try Task.checkCancellation()
        guard try CopyStamp(at: name, in: handle) == stamp else {
          throw CheckedDirectory.incomplete
        }
      }
      return totals
    }
  }
}
