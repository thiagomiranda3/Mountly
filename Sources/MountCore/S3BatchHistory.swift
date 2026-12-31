import Foundation

extension S3BatchRecord {
  package typealias Summary = BatchReceipts.Summary
  package typealias HistoryPage = BatchReceipts.HistoryPage

  package static func history(
    _ id: UUID, index: Int = 0, base: URL = root, isolation: isolated (any Actor)? = #isolation
  ) async throws -> HistoryPage {
    try await BatchReceipts.history(id, index: index, base: base, isolation: isolation)
  }

  /// A reused name does not move the selection to a different receipt.
  @concurrent package static func load(
    _ summary: Summary, profile: Profile, base: URL = root
  ) async throws -> S3BatchRecord {
    try Task.checkCancellation()
    guard summary.recognized, try FolderCopy.info(summary.id).map(CopyNode.init) == summary.node
    else { throw damaged }
    let record = try await load(summary.id, profile: profile, base: base)
    try Task.checkCancellation()
    guard record.node == summary.node else { throw damaged }
    return record
  }
}
