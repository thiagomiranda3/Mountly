import Foundation

#if DEBUG
  import Synchronization
#endif

/// One immutable slice for the recovery and transfer panels. A redraw never
/// opens a journal. The actions still validate the live journal before use.
package struct PendingPage: Sendable {
  package static let limit = 12
  package struct Row: Identifiable, Sendable {
    package let id: URL
    package let record: PendingUpload?
    let selection: PendingDiscard?
    package let names: WriteLocations?
    package let payload: RecoveryPayload?
    package let canSend: Bool
    package let canSavePrevious: Bool
    package let warn: Bool

    fileprivate init(_ folder: URL, id: UUID, profile: Profile?) {
      self.id = folder
      #if DEBUG
        PendingPage.opens.withLock { $0 += 1 }
      #endif
      let captured = try? PendingDiscard(folder)
      if let item = try? PendingUpload(folder: folder) {
        selection = captured
        record = item
        names = item.locations
        payload = nil
        canSend = profile.map(item.matches) == true
        canSavePrevious = names?.backup != nil && profile.map(item.canSavePrevious(using:)) == true
        warn = item.needsReview && (!item.canRecover || (profile != nil && !canSend))
      } else {
        selection = nil
        record = nil
        names = nil
        payload = try? RecoveryPayload(folder: folder, profile: id)
        canSend = false
        canSavePrevious = false
        warn = true
      }
    }
  }

  package let rows: [Row]
  package let index: Int
  package let total: Int
  package var first: Int { total == 0 ? 0 : index * Self.limit + 1 }
  package var last: Int { index * Self.limit + rows.count }
  #if DEBUG
    private static let opens = Mutex(0)
    package static var opened: Int { opens.withLock { $0 } }
  #endif

  @concurrent package static func load(
    id: UUID, profile: Profile?, index: Int, base: URL = Journal.root
  ) async throws -> PendingPage {
    try await RecoveryIO.read {
      try readPage(id: id, profile: profile, index: index, base: base)
    }
  }

  private static func readPage(id: UUID, profile: Profile?, index: Int, base: URL) throws
    -> PendingPage
  {
    try Task.checkCancellation()
    guard profile == nil || profile?.id == id else { throw Failure(L("Pendência incompatível.")) }
    let folders = try Journal.pending(id, base: base, includeDates: true)
    // Use a stable tie-breaker when multiple uploads started together.
    var ordered = [(url: URL, created: Date)]()
    ordered.reserveCapacity(folders.count)
    for folder in folders {
      try Task.checkCancellation()
      let properties = try? folder.resourceValues(forKeys: [.creationDateKey])
      ordered.append((folder, properties?.creationDate ?? Date.distantPast))
    }
    ordered.sort { a, b in
      if a.created != b.created { return a.created > b.created }
      return a.url.lastPathComponent < b.url.lastPathComponent
    }
    let page = min(max(index, 0), max(0, ordered.count - 1) / limit)
    let slice = ordered.dropFirst(page * limit).prefix(limit)
    let rows = try slice.map { item -> Row in
      try Task.checkCancellation()
      return Row(item.url, id: id, profile: profile)
    }
    return PendingPage(rows: rows, index: page, total: ordered.count)
  }
}
