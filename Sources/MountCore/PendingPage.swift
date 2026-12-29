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
  #if DEBUG || MOUNTLY_BENCH
    @TaskLocal static var starting: (@Sendable () -> Void)?
  #endif
  #if DEBUG
    private static let opens = Mutex(0)
    package static var opened: Int { opens.withLock { $0 } }
  #endif

  @concurrent package static func load(
    id: UUID, profile: Profile?, index: Int, base: URL = Journal.root
  ) async throws -> PendingPage {
    try await RecoveryIO.read(for: id) {
      try readPage(id: id, profile: profile, index: index, base: base)
    }
  }

  private static func readPage(id: UUID, profile: Profile?, index: Int, base: URL) throws
    -> PendingPage
  {
    try Task.checkCancellation()
    guard profile == nil || profile?.id == id else { throw Failure(L("Pendência incompatível.")) }
    #if DEBUG || MOUNTLY_BENCH
      starting?()
    #endif
    let selection = try Journal.page(id, index: index, limit: limit, base: base)
    let rows = try selection.rows.map { item -> Row in
      try Task.checkCancellation()
      return Row(item, id: id, profile: profile)
    }
    try Task.checkCancellation()
    return PendingPage(rows: rows, index: selection.index, total: selection.total)
  }
}
