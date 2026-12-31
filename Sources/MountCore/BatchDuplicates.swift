import Foundation

extension BatchNameRecord {
  /// Require unambiguous, exact spellings and the reviewed source version.
  /// The same name is legal in two distinct directories.
  struct Copies: Equatable {
    let original: Entry
    let duplicate: Entry?

    init?(
      _ pair: BatchNameFolder.Pair, entries: [Entry], separate: [Entry]? = nil,
      operation: BatchNameOperation = .duplicateS3
    ) {
      guard operation.duplicating, operation.acceptsVersion(pair.from) else { return nil }
      let source = BatchNameFolder.key(pair.from.name)
      let destination = BatchNameFolder.key(pair.to)
      guard separate != nil || source != destination else { return nil }
      var found = false
      var target: Entry?
      func accept(_ item: Entry) -> Bool {
        guard target == nil, item.name.utf8.elementsEqual(pair.to.utf8),
          item.size == pair.from.size, BatchNameFolder.eligible(item),
          operation.acceptsVersion(item)
        else { return false }
        target = item
        return true
      }
      for item in entries {
        let name = BatchNameFolder.key(item.name)
        if name == source {
          guard !found, pair.from == item else { return nil }
          found = true
        } else if separate == nil, name == destination, !accept(item) {
          return nil
        }
      }
      guard found else { return nil }
      if let separate {
        for item in separate where BatchNameFolder.key(item.name) == destination {
          guard accept(item) else { return nil }
        }
      }
      original = pair.from
      duplicate = target
    }

    init?(
      _ pair: BatchNameFolder.Pair, listings: BatchDirectories.Listings,
      operation: BatchNameOperation
    ) {
      self.init(
        pair, entries: listings.source, separate: listings.separate?.entries, operation: operation)
    }
  }

  /// Lost replies never become permission to copy. Even matching contents
  /// do not establish who created the new object.
  func observeDuplicate(
    _ pair: BatchNameFolder.Pair, expected: Data, on channel: BatchNameTransport
  ) async throws -> Observation {
    let directories = try header.directories()
    func current() async throws -> Copies? {
      let listings = try await channel.listings(directories)
      return Copies(pair, listings: listings, operation: header.format)
    }
    guard let files = try await current(),
      try await channel.digest(pair.source(in: directory), entry: files.original) == expected
    else { return .inconclusive }
    if let target = files.duplicate {
      guard
        try await channel.digest(pair.destination(in: directories.destination), entry: target)
          == expected
      else { return .inconclusive }
    }
    guard try await current() == files else { return .inconclusive }
    return files.duplicate == nil ? .original : .duplicated
  }
}
