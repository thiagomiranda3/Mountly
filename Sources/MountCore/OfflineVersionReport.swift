import Foundation

/// A report about the indexed versions, never authorization to write.
/// In particular, a matching time and size are not a content proof.
package struct OfflineVersionReport: Sendable {
  package enum Finding: Sendable, Equatable, CaseIterable {
    case changed, unlisted, added, spelling, uncertain
    case differentBytes, sameBytesNewVersion, notPrepared, unstable
  }
  package struct Reading: Sendable {
    package let path: String
    package let pass: Int
    package let passes: Int
    package let bytes: Int64
    package let size: Int64
    package let completed: Int
  }
  package struct Row: Sendable, Identifiable {
    package let path: String
    package let finding: Finding
    package let otherName: String?
    package let serverCopy: OfflineServerCopy?
    package var id: String { path }
  }
  package private(set) var rows = [Row]()
  package private(set) var matching = 0
  package private(set) var checksContent = false
  package private(set) var estimatedBytes: Int64 = 0
  package private(set) var comparableFiles = 0
  package private(set) var emptyFiles = 0
  package private(set) var compared = 0
  package private(set) var folders = 0
  package private(set) var counts = [Finding: Int]()
  package private(set) var completedAt = Date()
  package private(set) var batch: OfflineServerBatch?
  private var origin: Storage.Session?
  private var countsOnly = false
  // Only an explicit request for incoming versions retains any rows,
  // and only until this single connection finishes its bounded download.
  private var incoming: OfflinePreload?
  private var findings = 0
  private static let limit = 200_000

  private mutating func note(
    _ finding: Finding, _ path: String, other: String? = nil,
    entry: Entry? = nil, digest: Data? = nil
  ) throws {
    guard findings < Self.limit else { throw Self.tooLarge }
    findings += 1
    counts[finding, default: 0] += 1
    if countsOnly {
      if incoming != nil {
        if finding == .changed, let entry {
          incoming?.include(path, entry: entry)
        } else {
          // A missing row, an addition or a different spelling is a
          // manual decision. Do not broaden the saved selection.
          incoming?.requireReview()
        }
      }
      return
    }
    // Never attach an export to a missing, unstable or ambiguous spelling.
    var copy: OfflineServerCopy?
    if let origin, let entry {
      copy = OfflineServerCopy(path: path, entry: entry, digest: digest, origin: origin)
    }
    rows.append(Row(path: path, finding: finding, otherName: other, serverCopy: copy))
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

  /// Estimate only the payload of exact file pairs. A different size
  /// already proves a difference. Empty files need no content transfer.
  private mutating func include(_ entry: Entry, passes: Int) throws {
    guard entry.size >= 0 else { throw FolderComparison.changed }
    if entry.size == 0 {
      emptyFiles += 1
      return
    }
    let (bytes, overflow) = entry.size.multipliedReportingOverflow(by: Int64(passes))
    let (total, tooMany) = estimatedBytes.addingReportingOverflow(bytes)
    guard !overflow, !tooMany else { throw Self.tooLarge }
    estimatedBytes = total
    comparableFiles += 1
  }

  /// ExFAT.validate has already checked names and collisions on both
  /// sides. Sorted listings need no additional index. Otherwise keep
  /// only the relevant positions, never two complete maps of entries.
  static func requireSameFiles(_ before: [Entry], _ after: [Entry], wanted: Set<String>?) throws {
    if before == after { return }
    let names = wanted.map { Set($0.compactMap { $0.remoteName.map(ExFAT.foldedName) }) }
    func relevant(_ entry: Entry) -> Bool {
      names?.contains(ExFAT.foldedName(entry.name)) ?? true
    }
    var positions = [String: Int](minimumCapacity: names?.count ?? before.count)
    for (index, entry) in before.enumerated() {
      try Task.checkCancellation()
      if relevant(entry) { positions[entry.name] = index }
    }
    for entry in after {
      try Task.checkCancellation()
      guard relevant(entry) else { continue }
      guard let index = positions.removeValue(forKey: entry.name),
        entry.matchesExactly(before[index])
      else { throw FolderComparison.changed }
    }
    guard positions.isEmpty else { throw FolderComparison.changed }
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

  private mutating func checkContents(
    _ contents: OfflineContentCheck, path: String, entry: Entry, change: Finding?,
    receipt: EditSession.Revision?, passes: Int, lastFile: inout ContinuousClock.Instant
  ) async throws {
    guard entry.size > 0 else {
      if change == .changed { try note(.changed, path, entry: entry) }
      return
    }
    guard estimatedBytes <= contents.estimate else {
      throw Failure(L("A seleção mudou. Confira as versões novamente."), 412)
    }
    if comparableFiles == 1 || lastFile.duration(to: .now) >= .milliseconds(200) {
      contents.progress(
        .init(
          path: path, pass: 1, passes: passes, bytes: 0,
          size: entry.size, completed: compared))
      lastFile = .now
    }
    let outcome = try await contents.compare(
      path, entry: entry, receipt: receipt, passes: passes, completed: compared)
    switch outcome {
    case .equal(let digest):
      matching += 1
      if change == .changed { try note(.sameBytesNewVersion, path, entry: entry, digest: digest) }
    case .different(let digest):
      try note(.differentBytes, path, entry: entry, digest: digest)
    case .notPrepared:
      try note(.notPrepared, path, entry: entry)
      return
    case .unstable: try note(.unstable, path)
    }
    compared += 1
  }

  /// The metadata pass queries each necessary directory once. The
  /// optional content pass rechecks folders after reading. An unlisted
  /// directory represents its entire branch. Never speculate about children
  /// of a missing, renamed, new or incompatible path.
  @concurrent static func run(
    originals: [String: Entry], receipts: [String: EditSession.Revision], selection: Set<String>,
    kind: Provider, contents: OfflineContentCheck? = nil, origin: Storage.Session? = nil,
    list: @Sendable (String) async throws -> [Entry],
    progress: @Sendable (Int) async -> Void = { _ in }
  ) async throws -> Self {
    try await inspect(
      originals: originals, receipts: receipts, selection: selection,
      kind: kind, contents: contents, origin: origin, countsOnly: false, list: list,
      progress: progress)
  }

  package struct Summary: Sendable {
    package let differences: Int
    package let uncertain: Int
    package let matching: Int
    package let folders: Int
    package let completedAt: Date
    package var preparation: ListPreparation? = nil
  }

  /// A mount-time check needs only totals. Never retain, sort or later
  /// offer copies from a potentially obsolete background snapshot.
  @concurrent static func summarize(
    originals: [String: Entry], receipts: [String: EditSession.Revision], selection: Set<String>,
    kind: Provider, list: @Sendable (String) async throws -> [Entry]
  ) async throws -> Summary {
    try await assess(
      originals: originals, receipts: receipts, selection: selection, kind: kind,
      receiveChanges: false, list: list
    ).summary
  }

  @concurrent static func assess(
    originals: [String: Entry], receipts: [String: EditSession.Revision], selection: Set<String>,
    kind: Provider, receiveChanges: Bool, list: @Sendable (String) async throws -> [Entry]
  ) async throws -> (summary: Summary, incoming: OfflinePreload?) {
    let report = try await inspect(
      originals: originals, receipts: receipts, selection: selection,
      kind: kind, contents: nil, origin: nil, countsOnly: true, receiveChanges: receiveChanges,
      list: list, progress: { _ in })
    let unknown = report.counts[.uncertain, default: 0]
    let summary = Summary(
      differences: report.findings - unknown, uncertain: unknown,
      matching: report.matching, folders: report.folders, completedAt: report.completedAt)
    return (summary, report.incoming)
  }

  private static func inspect(
    originals: [String: Entry], receipts: [String: EditSession.Revision], selection: Set<String>,
    kind: Provider, contents: OfflineContentCheck?, origin: Storage.Session?, countsOnly: Bool,
    receiveChanges: Bool = false,
    list: @Sendable (String) async throws -> [Entry],
    progress: @Sendable (Int) async -> Void
  ) async throws -> Self {
    var scope = try Scope(selection, originals: originals, receipts: receipts)
    var report = Self()
    report.origin = origin
    report.countsOnly = countsOnly
    if receiveChanges, countsOnly, kind.web { report.incoming = OfflinePreload() }
    report.checksContent = contents != nil
    var pending = [""]
    var last = ContinuousClock.now
    var lastFile = last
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
      let comparedBefore = report.compared
      for now in listing {
        try Task.checkCancellation()
        guard let path = waiting.removeValue(forKey: ExFAT.foldedName(now.name)) else {
          if whole {
            try report.note(.added, parent.appendingRemote(now.name), entry: now)
          }
          continue
        }
        guard let before = receipts[path]?.remote ?? originals[path] else {
          throw Failure(L("Listagem incompleta ou ambígua."))
        }
        let change = difference(before, now, kind: kind)
        if report.incoming != nil, change == .changed,
          !before.versioned || before.etag.utf8.count <= 2
            || before.etag.utf8.elementsEqual(now.etag.utf8)
        {
          report.incoming?.requireReview()
        }
        if change != .spelling && !before.directory && !now.directory {
          if before.size != now.size {
            try report.note(contents == nil ? .changed : .differentBytes, path, entry: now)
            continue
          }
          let passes = OfflineContentCheck.reads(now, kind: kind)
          try report.include(now, passes: passes)
          if let contents {
            try await report.checkContents(
              contents, path: path, entry: now, change: change, receipt: receipts[path],
              passes: passes, lastFile: &lastFile)
            continue
          }
        }
        if let change {
          try report.note(
            change, path, other: change == .spelling ? now.name : nil,
            entry: change == .changed && !before.directory ? now : nil)
        } else if now.directory {
          // An initially empty folder had no descendants to contribute
          // to the index. It still belongs to a selected subtree.
          if whole { scope.whole.insert(path) }
          pending.append(path)
        } else {
          report.matching += 1
        }
      }
      if report.compared != comparedBefore {
        // Check the same complete directory again after the last GET.
        // Ignore unrelated siblings when only specific files were selected.
        try Task.checkCancellation()
        let latest = try await list(parent)
        try Task.checkCancellation()
        guard latest.count <= limit else { throw tooLarge }
        try ExFAT.validate(latest, in: parent)
        try Self.requireSameFiles(listing, latest, wanted: whole ? nil : expected)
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
    if !countsOnly {
      try report.rows.sort {
        try Task.checkCancellation()
        return $0.path.utf8.lexicographicallyPrecedes($1.path.utf8)
      }
    }
    if let origin {
      report.batch = try OfflineServerBatch(rows: report.rows, origin: origin)
    }
    report.completedAt = Date()
    return report
  }
}
