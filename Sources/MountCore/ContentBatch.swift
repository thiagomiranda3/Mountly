import Foundation

extension TransferPreview {
  /// Selection and cost estimation do not touch the network or the files.
  @concurrent package func selectContents(_ matching: [Int]? = nil) async throws -> ContentBatch {
    try checkSessions()
    var chosen = [Int]()
    var estimated: Int64 = 0
    var remote: Int64 = 0
    var last = -1
    for position in 0..<(matching?.count ?? items.count) {
      if position.isMultiple(of: 256) { try Task.checkCancellation() }
      let index = matching?[position] ?? position
      guard items.indices.contains(index), index > last else { throw FolderComparison.changed }
      last = index
      guard items[index].action == .unchecked else { continue }
      let pair = try contentPair(index)
      let cost = try pair.cost()
      guard cost.total <= Int64.max - estimated else { throw ContentBatch.tooLarge }
      estimated += cost.total
      remote += cost.remote
      chosen.append(index)
    }
    guard !chosen.isEmpty else { throw Failure(L("Nenhum arquivo para conferir."), 400) }
    try checkSessions()
    return ContentBatch(plan: self, indices: chosen, bytes: estimated, remoteBytes: remote)
  }

  fileprivate func contentPair(_ index: Int) throws -> ComparisonPair {
    let item = items[index]
    guard item.action == .unchecked, let from = item.source, let to = item.destination,
      !from.directory, !to.directory, from.name.utf8.elementsEqual(to.name.utf8),
      from.size >= 0, from.size == to.size
    else { throw FolderComparison.changed }
    let parent = item.id.remoteParent
    return ComparisonPair(
      source: .init(
        folder: parent.isEmpty ? source : source.child(parent), node: roots[parent],
        generation: sourceGeneration, entry: from),
      target: .init(
        folder: parent.isEmpty ? destination : destination.child(parent), node: targets[parent],
        generation: destinationGeneration, entry: to))
  }
}

extension ComparisonPair {
  func cost() throws -> (total: Int64, remote: Int64) {
    var total: Int64 = 0
    var remote: Int64 = 0
    for file in [source, target] {
      let (bytes, overflow) = file.entry.size.multipliedReportingOverflow(by: file.repeated ? 2 : 1)
      guard !overflow, bytes >= 0, bytes <= Int64.max - total else { throw ContentBatch.tooLarge }
      total += bytes
      if case .remote(let storage, _) = file.folder, storage.profile.kind != .demo {
        remote += bytes
      }
    }
    return (total, remote)
  }
}

package struct ContentBatch: Sendable {
  fileprivate static var tooLarge: Failure {
    Failure(L("A simulação excedeu o limite. Escolha uma subpasta."), 413)
  }
  package let plan: TransferPreview
  fileprivate let indices: [Int]
  package let bytes: Int64, remoteBytes: Int64
  package var count: Int { indices.count }
  package enum Progress: Sendable, Equatable {
    case starting
    case reading(number: Int, path: String, bytes: Int64)
    case validating
  }

  package func paths(_ range: Range<Int>) -> [String] {
    indices[range.clamped(to: indices.indices)].map { plan.items[$0].id }
  }

  /// The report is a point-in-time observation, not an input to any
  /// write. A failed list or cancelled task discards all partial results.
  @concurrent package func check(
    progress: (@Sendable (Progress) -> Void)? = nil
  ) async throws -> ContentReport {
    try Task.checkCancellation()
    progress?(.starting)
    try await plan.revalidate()
    var groups = [ContentReport.Outcome: [Int]]()
    var read: Int64 = 0
    for (offset, index) in indices.enumerated() {
      try plan.checkSessions()
      let pair = try plan.contentPair(index)
      let start = read
      let name = plan.items[index].id
      let report: (@Sendable (Int64) -> Void)?
      if let progress {
        report = { amount in
          progress(.reading(number: offset + 1, path: name, bytes: start + amount))
        }
      } else {
        report = nil
      }
      report?(0)
      let result = try await pair.compare(inBatch: true, progress: report)
      read += try pair.cost().total
      groups[result, default: []].append(index)
    }
    try plan.checkSessions()
    guard read == bytes else { throw FolderComparison.changed }
    progress?(.validating)
    try await plan.revalidate()
    try plan.checkSessions()
    return ContentReport(plan: plan, groups: groups)
  }
}

package struct ContentReport: Sendable {
  package enum Outcome: CaseIterable, Sendable {
    case different, uncertain, identical
  }
  private let plan: TransferPreview
  private let groups: [Outcome: [Int]]
  package let finished = Date()
  package var firstOutcome: Outcome {
    if count(.uncertain) > 0 { return .uncertain }
    return count(.different) > 0 ? .different : .identical
  }

  fileprivate init(plan: TransferPreview, groups: [Outcome: [Int]]) {
    self.plan = plan
    self.groups = groups
  }

  package func count(_ outcome: Outcome) -> Int { groups[outcome]?.count ?? 0 }

  package func paths(_ outcome: Outcome, _ range: Range<Int>) -> [String] {
    guard let indices = groups[outcome] else { return [] }
    return indices[range.clamped(to: indices.indices)].map { plan.items[$0].id }
  }
}
