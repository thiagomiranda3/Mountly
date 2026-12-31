import Foundation

extension S3BatchRecord {
  /// Compare observations from before and after the independent reads.
  /// A failed listing is never an empty listing. An implicit prefix is
  /// not proof that our exact zero-byte marker exists.
  private struct Snapshot {
    var entries = [String: Entry]()
    var markers = [String: Data]()

    func matches(_ other: Snapshot) -> Bool {
      guard markers == other.markers, entries.count == other.entries.count else { return false }
      for (key, entry) in entries {
        guard other.entries[key]?.matchesExactly(entry) == true else { return false }
      }
      return true
    }
  }

  private func snapshot(
    _ storage: Storage, tree: S3ReviewTree, session: UInt64
  ) async throws -> Snapshot {
    try Task.checkCancellation()
    try storage.checkReadSession(session)
    try await storage.validateS3Base("", session: session)
    storage.refresh()
    var result = Snapshot()
    let unexpected = Failure(
      L("Há itens inesperados na pasta do cofre no S3. Preserve as duas cópias."), 412)
    var queue = [""]
    var cursor = 0
    while cursor < queue.count {
      try Task.checkCancellation()
      let parent = queue[cursor]
      cursor += 1
      guard let children = tree.groups[parent] else { throw Self.damaged }
      let entries = try await storage.reviewedChildren(parent, session: session)
      for (index, entry) in entries.enumerated() {
        if index.isMultiple(of: 256) { try Task.checkCancellation() }
        guard let exact = children[TransferPreview.folded(entry.name)] else {
          if header.vault && !parent.isEmpty { throw unexpected }
          continue
        }
        let key = parent.appendingRemote(exact)
        guard exact.utf8.elementsEqual(entry.name.utf8), result.entries[key] == nil else {
          throw FolderComparison.changed
        }
        result.entries[key] = entry
        if tree.groups[key] != nil {
          guard entry.directory else { throw FolderComparison.changed }
          queue.append(key)
        }
      }
    }
    for item in items where item.marker && result.entries[item.key]?.directory == true {
      try Task.checkCancellation()
      if header.vault, try await !storage.reviewedChildren(item.key, session: session).isEmpty {
        throw unexpected
      }
      do {
        result.markers[item.key] = try await storage.markerProof(item.key, session: session)
      } catch let failure as Failure where failure.status == 404 {
        // The prefix has descendants but no marker. Preserve the mismatch.
      }
    }
    try storage.checkReadSession(session)
    return result
  }

  /// This inspection can run with a read-only account. No method on the
  /// record can resume a PUT, delete a key or create a new transfer.
  @concurrent package func check(
    using storage: Storage, session: UInt64,
    progress: (@Sendable (ContentBatch.Progress) -> Void)? = nil
  ) async throws -> S3BatchReport {
    try Task.checkCancellation()
    let profile = storage.profile
    guard profile.kind == .s3, profile.id == header.profile,
      header.target == profile.recoveryTarget(header.prefix)
    else { throw Self.mismatched }
    try storage.checkReadSession(session)
    progress?(.starting)
    let tree = try S3ReviewTree(items.lazy.map(\.key))
    let before = try await snapshot(storage, tree: tree, session: session)
    var groups = [S3BatchReport.Outcome: [Int]]()
    var received: Int64 = 0
    for (index, item) in items.enumerated() {
      try Task.checkCancellation()
      try storage.checkReadSession(session)
      let start = received
      let key = item.key
      progress?(.reading(number: index + 1, path: key, bytes: start))
      try Task.checkCancellation()
      guard let current = before.entries[key] else {
        groups[.missing, default: []].append(index)
        continue
      }
      let equal: Bool
      if let expected = item.digest {
        if !current.directory, current.size == item.bytes {
          guard current.versioned else { throw FolderComparison.changed }
          let observe: (@Sendable (Int64) -> Void)?
          if let progress {
            observe = { bytes in
              progress(.reading(number: index + 1, path: key, bytes: start + bytes))
            }
          } else {
            observe = nil
          }
          let digest = try await storage.comparisonDigest(
            key, entry: current, session: session, observe: observe)
          equal = digest == expected
          received += item.bytes
          progress?(.reading(number: index + 1, path: key, bytes: received))
        } else {
          equal = false
        }
      } else {
        equal = current.directory && before.markers[key] != nil
      }
      let outcome: S3BatchReport.Outcome =
        equal ? (index < confirmed ? .confirmed : .unconfirmed) : .different
      groups[outcome, default: []].append(index)
    }
    try Task.checkCancellation()
    progress?(.validating)
    let after = try await snapshot(storage, tree: tree, session: session)
    guard before.matches(after) else { throw FolderComparison.changed }
    try Task.checkCancellation()
    try storage.checkReadSession(session)
    return S3BatchReport(record: self, groups: groups, received: received)
  }
}

package struct S3BatchReport: Sendable {
  package enum Outcome: CaseIterable, Sendable {
    case different, unconfirmed, missing, confirmed
  }

  fileprivate let record: S3BatchRecord
  fileprivate let groups: [Outcome: [Int]]
  package let received: Int64
  package let finished = Date()
  package var firstOutcome: Outcome {
    Outcome.allCases.first { count($0) > 0 } ?? .unconfirmed
  }

  package func count(_ outcome: Outcome) -> Int { groups[outcome]?.count ?? 0 }

  package func paths(_ outcome: Outcome, _ range: Range<Int>) -> [String] {
    guard let indices = groups[outcome] else { return [] }
    return indices[range.clamped(to: indices.indices)].map {
      let item = record.items[$0]
      return item.key + (item.marker ? "/" : "")
    }
  }
}
