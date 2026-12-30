import Foundation

/// Filter an immutable report, keeping the actual file identifiers (array
/// indices), spelling, order and version proofs. Filtering never selects
/// items. Never hand off an export that includes hidden selections.
package struct OfflineBatchPicker: Sendable {
  package enum Action: Sendable { case only, include, exclude }

  package private(set) var choice: OfflineBatchChoice
  package private(set) var term = ""
  package private(set) var checkedOnly = false
  private var matches: [Int]?
  package private(set) var marked: Int

  package init(_ choice: OfflineBatchChoice) {
    self.choice = choice
    marked = choice.count
  }

  package var count: Int { matches?.count ?? choice.batch.count }
  package var hidden: Int { choice.count - marked }
  package var export: OfflineBatchChoice? { hidden == 0 && marked > 0 ? choice : nil }

  package func index(at position: Int) -> Int? {
    guard (0..<count).contains(position) else { return nil }
    return matches?[position] ?? position
  }

  package mutating func set(_ index: Int, at position: Int, enabled: Bool) {
    guard self.index(at: position) == index, choice.includes(index) != enabled else { return }
    choice.set(index, enabled: enabled)
    marked += enabled ? 1 : -1
    if checkedOnly && !enabled { matches?.remove(at: position) }
  }

  @concurrent package func filtered(by text: String, checkedOnly: Bool) async throws -> Self {
    try Task.checkCancellation()
    var result = Self(choice)
    let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if term.isEmpty && !checkedOnly { return result }
    let filter = NameFilter(term)
    var found = [Int]()
    var marked = 0
    for (index, file) in choice.batch.files.enumerated() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      let included = choice.includes(index)
      if checkedOnly && !included { continue }
      guard filter.matches(file.path) else { continue }
      found.append(index)
      if included { marked += 1 }
    }
    try Task.checkCancellation()
    result.matches = found
    result.term = term
    result.checkedOnly = checkedOnly
    result.marked = marked
    return result
  }

  /// Bulk actions affect every matching page. Publish only a complete,
  /// still-current snapshot so a cancelled operation has no side effects.
  @concurrent package func applying(_ action: Action) async throws -> Self {
    try Task.checkCancellation()
    guard count > 0 else { return self }
    var result = self
    let enabled = action != .exclude
    if let matches, matches.count < choice.batch.count {
      if action == .only { result.choice.selectAll(false) }
      for (offset, index) in matches.enumerated() {
        if offset.isMultiple(of: 256) { try Task.checkCancellation() }
        result.choice.set(index, enabled: enabled)
      }
    } else {
      result.choice.selectAll(enabled)
    }
    result.marked = enabled ? count : 0
    if checkedOnly && !enabled { result.matches = [] }
    try Task.checkCancellation()
    return result
  }
}
