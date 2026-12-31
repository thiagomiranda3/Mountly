import Foundation

extension BatchNameRecord {
  private func matches(_ other: Self, last count: Int) -> Bool {
    header.format == other.header.format && count > 0 && count <= pairs.count
      && other.pairs.count == count
      && other.directory.utf8.elementsEqual(directory.utf8)
      && other.header.target == header.target
      && header.digests.suffix(count).elementsEqual(other.header.digests)
      && header.revisions?.suffix(count) == other.header.revisions?.suffix(count)
      && zip(pairs.suffix(count), other.pairs).allSatisfy {
        $0.from.matchesExactly($1.from) && $0.to.utf8.elementsEqual($1.to.utf8)
      }
  }

  /// Open the linked result locally. A date or position in the history
  /// cannot identify two batches started in the same second.
  @concurrent package func continuation(profile: Profile) async throws -> Self {
    guard let id = finish?.nextID,
      profile.id == header.profile
    else { throw BatchReceipts.damaged }
    return try await RecoveryIO.read(for: profile.id) {
      try Self.inspect(url, matching: node, profile: profile) { current in
        guard current.finish?.nextID == id, current.receipts == receipts,
          matches(current, last: pairs.count)
        else { throw BatchReceipts.damaged }
      }
      let child = url.deletingLastPathComponent().appendingPathComponent(
        id.uuidString, isDirectory: true)
      let folder = try JournalFiles.Directory(child)
      return try Self.inspect(child, matching: folder.node, profile: profile) { record in
        guard matches(record, last: unattempted) else { throw BatchReceipts.damaged }
        return record
      }
    }
  }

  /// Reacquire the original receipt under its writer lock. In particular,
  /// a truncated ledger without a final count is never a list of safe rows.
  func withRemaining<Value>(
    profile: Profile, _ body: (Finish) throws -> Value
  ) throws -> Value {
    guard canContinue, profile.allowsBatch(header.format),
      profile.id == header.profile, try header.directories().target(profile) == header.target
    else { throw BatchNameFolder.changed }
    return try Self.inspect(url, matching: node, profile: profile) { observed in
      guard !observed.continued else {
        throw Failure(
          L("Este lote já teve uma continuação. Confira o histórico."), 412)
      }
      guard let finish = observed.finish, observed.canContinue, observed.receipts == receipts,
        observed.header.id == header.id, observed.header.ledger == header.ledger,
        observed.header.started == header.started, matches(observed, last: pairs.count)
      else { throw BatchReceipts.damaged }
      return try body(finish)
    }
  }

  /// Link the new durable journal before the first mutation. A crash in
  /// between leaves a record without a final count, never a second approval.
  func follow<Value>(
    with id: UUID, profile: Profile, base: URL, create: () throws -> Value
  ) throws -> Value {
    let parent = base.appendingPathComponent(profile.id.uuidString, isDirectory: true)
    guard url.deletingLastPathComponent().path.utf8.elementsEqual(parent.path.utf8),
      id != header.id
    else { throw BatchReceipts.damaged }
    return try withRemaining(profile: profile) { original in
      let marker = url.appendingPathComponent(Self.completion)
      let before = try JournalFiles.File(at: marker.path)
      let child = try create()
      guard try JournalFiles.Directory(url).node == node,
        try JournalFiles.File(at: marker.path) == before
      else { throw BatchReceipts.damaged }
      var next = original
      if header.format.duplicating {
        next.successor = id
      } else {
        next.renameSuccessor = id
      }
      try DiskState.write(next, to: marker, durable: true)
      let saved = try BatchReceipts.read(Finish.self, Self.completion, in: url, maximum: 4096)
      guard saved.id == header.id, saved.count == receipts, saved.matches(header.format),
        saved.nextID == id,
        try JournalFiles.Directory(url).node == node
      else { throw BatchReceipts.damaged }
      return child
    }
  }
}
