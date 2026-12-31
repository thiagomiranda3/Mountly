import Foundation

extension Remote {
  /// Stream a single pinned response through the bounded proof reader. Never
  /// assemble an object in memory or use cached blocks for a receipt.
  func batchS3Digest(_ path: String, _ entry: Entry, check: () throws -> Void) throws -> Data {
    guard p.kind == .s3, readSession != nil, BatchNameFolder.eligible(entry),
      BatchNameFolder.canDuplicate(entry),
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true
    else { throw BatchNameFolder.unavailable }
    try check()
    if entry.size == 0 { return try digestEmptyWebFile(path, entry: entry, check: check) }
    return try streamDigest(path, entry: entry, retaining: nil, check: check)
  }
}

extension BatchNameRecord {
  /// Match both spellings and the reviewed version of the original. An
  /// alternate spelling or a directory at either name is inconclusive.
  struct Copies: Equatable {
    let original: Entry
    let duplicate: Entry?

    init?(_ pair: BatchNameFolder.Pair, entries: [Entry]) {
      let source = BatchNameFolder.key(pair.from.name)
      let destination = BatchNameFolder.key(pair.to)
      guard source != destination else { return nil }
      var found = false
      var target: Entry?
      for item in entries {
        let name = BatchNameFolder.key(item.name)
        if name == source {
          guard !found, pair.from == item else { return nil }
          found = true
        } else if name == destination {
          guard target == nil, item.name.utf8.elementsEqual(pair.to.utf8),
            item.size == pair.from.size, BatchNameFolder.eligible(item),
            BatchNameFolder.canDuplicate(item)
          else { return nil }
          target = item
        }
      }
      guard found else { return nil }
      original = pair.from
      duplicate = target
    }
  }

  /// Lost replies never become permission to copy. Even matching contents
  /// do not establish who created the new object.
  func observeDuplicate(
    _ pair: BatchNameFolder.Pair, entries: [Entry], expected: Data, on channel: BatchNameTransport
  ) async throws -> Observation {
    guard let files = Copies(pair, entries: entries),
      try await channel.digest(pair.source(in: directory), entry: files.original) == expected
    else { return .inconclusive }
    if let target = files.duplicate {
      guard try await channel.digest(pair.destination(in: directory), entry: target) == expected
      else { return .inconclusive }
    }
    let latest = try await channel.listing(directory)
    guard Copies(pair, entries: latest) == files else { return .inconclusive }
    return files.duplicate == nil ? .original : .duplicated
  }
}
