import Foundation

/// Compare complete listings only. Simulation neither downloads payloads nor
/// creates workspaces, and never interprets an omitted item as a deletion.
package struct TransferPreview: Sendable {
  package enum Action: Sendable, CaseIterable {
    case create, preserve, unchecked, conflict
  }
  package enum Conflict: Sendable {
    case spelling, kind, length, unsupported, unwritable
  }
  package struct Item: Identifiable, Sendable {
    package let id: String
    package let action: Action
    package let conflict: Conflict?
    let source: Entry?
    let destination: Entry?
    package var directory: Bool { source?.directory ?? destination?.directory ?? false }
    package var size: Int64? { directory ? nil : (source?.size ?? destination?.size) }
    package var otherName: String? {
      guard let first = source?.name, let second = destination?.name,
        !first.utf8.elementsEqual(second.utf8)
      else { return nil }
      return second
    }
  }

  package let source: ComparisonFolder, destination: ComparisonFolder
  package private(set) var items = [Item]()
  package private(set) var files = 0, folders = 0, conflicts = 0, unchecked = 0
  package private(set) var bytes: Int64 = 0
  package var creations: Int { files + folders }
  package var preserved: Int { items.count - creations - conflicts - unchecked }
  let sourceGeneration: UInt64, destinationGeneration: UInt64
  let selection: LocalTransferSelection?
  package var sourceLabel: String {
    selection?.receivedAttachments == true ? L("Anexos recebidos neste Mac") : source.label
  }
  private(set) var roots = [String: CopyNode]()
  private(set) var targets = [String: CopyNode]()

  @concurrent package func matching(action: Action?, query: String) async throws -> [Int] {
    try await filtered(action: action, query: query).indices
  }

  @concurrent package func filtered(action: Action?, query: String) async throws -> (
    indices: [Int], includesNewItems: Bool, includesUnchecked: Bool
  ) {
    var matches = [Int]()
    var includesNewItems = false, includesUnchecked = false
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    for (index, item) in items.enumerated() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      if let action, item.action != action { continue }
      if term.isEmpty || item.id.localizedStandardContains(term)
        || item.otherName?.localizedStandardContains(term) == true
      {
        matches.append(index)
        if item.action == .create { includesNewItems = true }
        if item.action == .unchecked { includesUnchecked = true }
      }
    }
    try Task.checkCancellation()
    return (matches, includesNewItems, includesUnchecked)
  }

  private struct Step {
    let relative: String
    let destinationPresent: Bool
    var index: Int?
  }

  static func folded(_ name: String) -> String {
    // Keep normalization and full case folding for all Unicode input.
    // ASCII is already normalized and has no multi-scalar case mappings.
    if name.utf8.withContiguousStorageIfAvailable({ $0.allSatisfy { $0 < 128 } }) == true {
      return name.lowercased()
    }
    return name.folding(options: .caseInsensitive, locale: nil)
      .precomposedStringWithCanonicalMapping
  }

  private static func classify(_ row: FolderComparison.Row, ambiguous: Bool) -> (Action, Conflict?)
  {
    guard let from = row.left else { return ambiguous ? (.conflict, .spelling) : (.preserve, nil) }
    if ambiguous { return (.conflict, .spelling) }
    if from.etag == "unsupported" || row.right?.etag == "unsupported" {
      return (.conflict, .unsupported)
    }
    guard let to = row.right else { return (.create, nil) }
    guard from.name.utf8.elementsEqual(to.name.utf8) else { return (.conflict, .spelling) }
    guard from.directory == to.directory else { return (.conflict, .kind) }
    if from.directory { return (.preserve, nil) }
    return from.size == to.size ? (.unchecked, nil) : (.conflict, .length)
  }

  private func fits(_ relative: String, directory: Bool) throws -> Bool {
    switch destination {
    case .local(let url):
      return url.path.utf8.count + 1 + relative.utf8.count < Int(MAXPATHLEN)
    case .remote(let storage, let root):
      let path = try storage.profile.path(root.appendingRemote(relative))
      return storage.profile.kind != .s3 || path.utf8.count + (directory ? 1 : 0) <= 1024
    }
  }

  private mutating func include(
    _ rows: [FolderComparison.Row], parent: String, pending: inout [Step]
  ) throws {
    guard items.count <= 200_000 - rows.count else { throw Self.tooLarge }
    var names = Set<String>()
    var duplicates = Set<String>()
    for item in rows {
      let folded = Self.folded(item.id)
      if !names.insert(folded).inserted { duplicates.insert(folded) }
    }
    for row in rows {
      try Task.checkCancellation()
      let relative = parent.appendingRemote(row.id)
      let ambiguous = !duplicates.isEmpty && duplicates.contains(Self.folded(row.id))
      var (action, reason) = Self.classify(row, ambiguous: ambiguous)
      if action == .create, let entry = row.left {
        if try !fits(relative, directory: entry.directory) {
          action = .conflict
          reason = .unwritable
        } else if entry.directory {
          folders += 1
        } else {
          guard entry.size <= Int64.max - bytes else { throw Self.tooLarge }
          files += 1
          bytes += entry.size
        }
      }
      if action == .conflict { conflicts += 1 }
      if action == .unchecked { unchecked += 1 }
      if action != .conflict && row.left?.directory == true {
        guard pending.count < 4096 else { throw Self.tooLarge }
        _ = try pathParts(relative)
        pending.append(
          Step(relative: relative, destinationPresent: row.right != nil, index: items.count))
      }
      items.append(
        Item(
          id: relative, action: action, conflict: reason, source: row.left, destination: row.right))
    }
  }

  private static var tooLarge: Failure {
    Failure(L("A simulação excedeu o limite. Escolha uma subpasta."), 413)
  }

  func checkSessions() throws {
    try Task.checkCancellation()
    guard source.generation == sourceGeneration && destination.generation == destinationGeneration
    else { throw FolderComparison.changed }
  }

  @concurrent package static func load(
    from source: ComparisonFolder, to destination: ComparisonFolder,
    selection: LocalTransferSelection? = nil,
    progress: @Sendable (Int) async -> Void = { _ in }
  ) async throws -> Self {
    try await load(
      from: source, to: destination, selection: selection, excluding: nil, progress: progress)
  }

  private static func load(
    from source: ComparisonFolder, to destination: ComparisonFolder,
    selection: LocalTransferSelection?, excluding workspace: Entry?,
    progress: @Sendable (Int) async -> Void
  ) async throws -> Self {
    let a = source.generation
    let b = destination.generation
    let left = try await source.pinned()
    if let selection {
      guard case .local(let folder) = left, case .remote = destination,
        folder.path.utf8.elementsEqual(selection.folder.path.utf8)
      else { throw LocalTransferSelection.invalid }
    }
    let right = try await destination.pinned()
    var result = Self(
      source: left, destination: right, sourceGeneration: a, destinationGeneration: b,
      selection: selection)
    var pending = [Step(relative: "", destinationPresent: true)]
    var cursor = 0
    while cursor < pending.count {
      try result.checkSessions()
      let step = pending[cursor]
      cursor += 1
      let entries: [Entry], from: CopyNode?
      if step.relative.isEmpty, let selection {
        entries = try selection.current(in: selection.folder)
        from = selection.root
      } else {
        (entries, from) = try await left.contents(
          relative: step.relative, onDevice: selection?.root.device,
          matching: step.index.flatMap { result.items[$0].source })
      }
      var (counterparts, to) =
        step.destinationPresent
        ? try await right.contents(relative: step.relative) : ([], nil)
      if step.relative.isEmpty, let selection {
        counterparts = try selection.counterparts(counterparts)
      }
      if step.relative.isEmpty, let workspace {
        guard workspace.directory, case .local = right,
          let index = counterparts.firstIndex(where: { $0.matchesExactly(workspace) })
        else { throw FolderComparison.changed }
        counterparts.remove(at: index)
      }
      result.roots[step.relative] = from
      result.targets[step.relative] = to
      let comparison = try FolderComparison.merge(left, right, entries, counterparts)
      try result.include(comparison.rows, parent: step.relative, pending: &pending)
      if cursor == pending.count || cursor.isMultiple(of: 32) {
        await progress(result.items.count)
      }
    }
    try selection?.checkAfterListing()
    try result.checkSessions()
    return result
  }

  /// Rebuild the view without trusting a previously cached name. A second
  /// plan must agree even on kept files and their exact names.
  @concurrent package func revalidate() async throws {
    try await revalidate(omitting: nil)
  }

  // A pause during publication can last hours. Compare all original
  // remote entries, allowing only the local side of the tree to differ.
  func revalidateSource() async throws {
    try checkSessions()
    let fresh = try await Self.load(from: source, to: destination, selection: selection)
    guard fresh.source.label.utf8.elementsEqual(source.label.utf8) else {
      throw FolderComparison.changed
    }
    var before = items.lazy.filter { $0.source != nil }.makeIterator()
    for item in fresh.items where item.source != nil {
      try Task.checkCancellation()
      guard let expected = before.next(), item.id.utf8.elementsEqual(expected.id.utf8),
        let entry = expected.source, item.source?.matchesExactly(entry) == true
      else { throw FolderComparison.changed }
    }
    guard before.next() == nil else { throw FolderComparison.changed }
    try checkSessions()
  }

  // Ignore exactly our private workspace with the expected name,
  // directory identity and change time.
  func revalidate(omitting workspace: Entry?) async throws {
    try checkSessions()
    let fresh = try await Self.load(
      from: source, to: destination, selection: selection, excluding: workspace
    ) { _ in }
    guard source.label.utf8.elementsEqual(fresh.source.label.utf8),
      destination.label.utf8.elementsEqual(fresh.destination.label.utf8),
      items.count == fresh.items.count, roots == fresh.roots, targets == fresh.targets
    else { throw FolderComparison.changed }
    func same(_ a: Entry?, _ b: Entry?) -> Bool {
      if let a, let b { return a.matchesExactly(b) }
      return a == nil && b == nil
    }
    for (before, now) in zip(items, fresh.items) {
      try Task.checkCancellation()
      guard before.id.utf8.elementsEqual(now.id.utf8), before.action == now.action,
        same(before.source, now.source), same(before.destination, now.destination)
      else { throw FolderComparison.changed }
    }
    try checkSessions()
  }
}
