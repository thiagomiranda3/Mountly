import Foundation

/// A report about the indexed versions, never authorization to write.
/// In particular, a matching time and size are not a content proof.
package struct OfflineVersionReport: Sendable {
  package enum Finding: Sendable, Equatable, CaseIterable {
    case changed, unlisted, added, spelling, uncertain
  }
  package struct Row: Sendable, Identifiable {
    package let path: String
    package let finding: Finding
    package let otherName: String?
    package var id: String { path }
  }
  package private(set) var rows = [Row]()
  package private(set) var matching = 0
  package private(set) var folders = 0
  package private(set) var counts = [Finding: Int]()
  package private(set) var completedAt = Date()
  private static let limit = 200_000

  private mutating func note(_ finding: Finding, _ path: String, other: String? = nil) throws {
    guard rows.count < Self.limit else { throw Self.tooLarge }
    rows.append(Row(path: path, finding: finding, otherName: other))
    counts[finding, default: 0] += 1
  }

  static var tooLarge: Failure {
    Failure(L("A conferência excedeu o limite. Escolha uma pasta menor."), 413)
  }

  static func difference(_ before: Entry, _ now: Entry, kind: Provider) -> Finding? {
    if !before.name.utf8.elementsEqual(now.name.utf8) { return .spelling }
    if before.directory != now.directory { return .changed }
    if before.directory { return nil }
    if before.size != now.size { return .changed }
    if kind == .dav || kind == .s3, before.versioned, now.versioned,
      before.etag.utf8.count > 2, now.etag.utf8.count > 2
    {
      return before.etag.utf8.elementsEqual(now.etag.utf8) ? nil : .changed
    }
    if before.modified.timeIntervalSince1970 > 0, now.modified.timeIntervalSince1970 > 0,
      before.modified != now.modified
    {
      return .changed
    }
    return .uncertain
  }

  /// Include only ancestors needed to reach a selection. For a selected
  /// directory include its indexed descendants and subsequent receipts.
  /// A single-file check never scans the rest of the local index.
  private struct Scope {
    var children = [String: Set<String>]()
    var whole = Set<String>()

    init(
      _ selected: Set<String>, originals: [String: Entry], receipts: [String: EditSession.Revision]
    ) throws {
      guard !selected.isEmpty else {
        throw Failure(L("Selecione arquivos ou pastas do índice original."))
      }
      for path in selected {
        try Task.checkCancellation()
        guard let index = originals.index(forKey: path),
          originals[index].key.utf8.elementsEqual(path.utf8)
        else { throw Failure(L("Selecione arquivos ou pastas do índice original.")) }
        if originals[index].value.directory { whole.insert(path) }
        var current = path
        while !current.isEmpty {
          let parent = current.remoteParent
          if !children[parent, default: []].insert(current).inserted { break }
          current = parent
        }
      }
      guard !whole.isEmpty else { return }
      var outside: Set<String> = [""]
      func include(_ path: String) throws {
        try Task.checkCancellation()
        let parent = path.remoteParent
        if outside.contains(parent) { return }
        if !whole.contains(parent) {
          var ancestor = parent
          while !whole.contains(ancestor), !outside.contains(ancestor) {
            ancestor = ancestor.remoteParent
          }
          guard whole.contains(ancestor) else {
            outside.insert(parent)
            return
          }
          whole.insert(parent)
        }
        children[parent, default: []].insert(path)
      }
      for path in originals.keys { try include(path) }
      for path in receipts.keys where originals[path] == nil { try include(path) }
    }
  }

  /// The remote is queried once per necessary directory. An unlisted
  /// directory represents its entire branch. Never speculate about children
  /// of a missing, renamed, new or incompatible path.
  @concurrent static func run(
    originals: [String: Entry], receipts: [String: EditSession.Revision], selection: Set<String>,
    kind: Provider, list: @Sendable (String) async throws -> [Entry],
    progress: @Sendable (Int) async -> Void = { _ in }
  ) async throws -> Self {
    var scope = try Scope(selection, originals: originals, receipts: receipts)
    var report = Self()
    var pending = [""]
    var last = ContinuousClock.now
    while let parent = pending.popLast() {
      try Task.checkCancellation()
      let listing = try await list(parent)
      try Task.checkCancellation()
      guard listing.count <= limit, report.folders < limit else { throw tooLarge }
      try ExFAT.validate(listing, in: parent)
      let whole = scope.whole.contains(parent)
      let expected = scope.children.removeValue(forKey: parent) ?? []
      var waiting = [String: String](minimumCapacity: expected.count)
      for path in expected {
        try Task.checkCancellation()
        guard let name = path.remoteName,
          waiting.updateValue(path, forKey: ExFAT.foldedName(name)) == nil
        else { throw Failure(L("Listagem incompleta ou ambígua.")) }
      }
      for now in listing {
        try Task.checkCancellation()
        guard let path = waiting.removeValue(forKey: ExFAT.foldedName(now.name)) else {
          if whole {
            try report.note(.added, parent.appendingRemote(now.name))
          }
          continue
        }
        guard let before = receipts[path]?.remote ?? originals[path] else {
          throw Failure(L("Listagem incompleta ou ambígua."))
        }
        if let change = difference(before, now, kind: kind) {
          try report.note(change, path, other: change == .spelling ? now.name : nil)
        } else if now.directory {
          // An initially empty folder had no descendants to contribute
          // to the index. It still belongs to a selected subtree.
          if whole { scope.whole.insert(path) }
          pending.append(path)
        } else {
          report.matching += 1
        }
      }
      for path in waiting.values {
        try Task.checkCancellation()
        try report.note(.unlisted, path)
      }
      report.folders += 1
      if pending.isEmpty || last.duration(to: .now) > .milliseconds(200) {
        await progress(report.folders)
        last = .now
      }
    }
    try Task.checkCancellation()
    try report.rows.sort {
      try Task.checkCancellation()
      return $0.path.utf8.lexicographicallyPrecedes($1.path.utf8)
    }
    report.completedAt = Date()
    return report
  }
}
