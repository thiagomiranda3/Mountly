import CryptoKit
import Foundation

extension OfflineInventory {
  /// With only a few originals on this Mac, avoid a failed lookup for
  /// every other file in the remote index. This estimate can only report
  /// bytes still needed. A ready disk always passes the ordinary scan.
  func sparseTotals() throws -> Totals? {
    guard originals.count >= 512 else { return nil }
    try Task.checkCancellation()
    let limit = min(512, originals.count / 32)
    var state = stat()
    guard lstat(archive.path, &state) == 0,
      let names = try? CheckedDirectory(archive, maxEntries: limit).verified()
    else { return nil }
    return try CheckedDirectory.withDirectory(archive, initial: state) { handle in
      var stored = [String: CopyStamp](minimumCapacity: names.count)
      var sizes = Set<Int64>()
      var prefixes = Set<UInt64>()
      for name in names {
        try Task.checkCancellation()
        if name.hasSuffix(".blocks") { continue }
        guard name.utf8.count == 64,
          name.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          let prefix = UInt64(name.prefix(16), radix: 16),
          let stamp = try? CopyStamp(at: name, in: handle), stamp.modified.bytes > 0
        else { return nil }
        prefixes.insert(prefix)
        stored[name] = stamp
        sizes.insert(stamp.modified.bytes)
      }
      var totals = Totals()
      var remaining = stored
      // Avoid rendering 64 hex characters for every same-size file.
      // Only a full match can take an entry out of the dictionary.
      func match(_ path: String) -> CopyStamp? {
        let hash = EditSession.savedIdentifier(path)
        let prefix = hash.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard prefixes.contains(prefix) else { return nil }
        return remaining.removeValue(forKey: lowerHex(hash))
      }
      for (path, entry) in originals {
        try Task.checkCancellation()
        guard !entry.directory, entry.size != 0 else { continue }
        // Size can only rule out a candidate. Every stored original must
        // have the exact expected name and size or we start over.
        if !remaining.isEmpty && sizes.contains(entry.size),
          let stamp = match(path)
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
