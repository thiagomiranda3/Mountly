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
  private(set) var roots = [String: CopyNode]()
  private(set) var targets = [String: CopyNode]()

  @concurrent package func matching(action: Action?, query: String) async throws -> [Int] {
    try await filtered(action: action, query: query).indices
  }

  @concurrent package func filtered(action: Action?, query: String) async throws -> (
    indices: [Int], includesNewItems: Bool
  ) {
    var matches = [Int]()
    var includesNewItems = false
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    for (index, item) in items.enumerated() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      if let action, item.action != action { continue }
      if term.isEmpty || item.id.localizedStandardContains(term)
        || item.otherName?.localizedStandardContains(term) == true
      {
        matches.append(index)
        if item.action == .create { includesNewItems = true }
      }
    }
    try Task.checkCancellation()
    return (matches, includesNewItems)
  }

  private struct Step {
    let relative: String
    let destinationPresent: Bool
  }

  private static func pinned(_ folder: ComparisonFolder) async throws -> ComparisonFolder {
    switch folder {
    case .local(let url):
      guard url.isFileURL, let info = try FolderCopy.info(url), info.st_mode & S_IFMT == S_IFDIR,
        let path = realpath(url.path, nil)
      else { throw FolderComparison.changed }
      defer { free(path) }
      let exact = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
      guard try FolderCopy.info(exact).map(CopyNode.init) == CopyNode(info) else {
        throw FolderComparison.changed
      }
      return .local(exact)
    case .remote(let storage, let path):
      let (exact, entry) = try await storage.resolvedItem(path, fresh: true)
      guard entry?.directory == true else { throw FolderComparison.changed }
      return .remote(storage, exact)
    }
  }

  private static func read(_ base: ComparisonFolder, relative: String) async throws -> (
    [Entry], CopyNode?
  ) {
    let folder = relative.isEmpty ? base : base.child(relative)
    switch folder {
    case .remote:
      return (try await folder.listing(refresh: false), nil)
    case .local(let url):
      let fd = Darwin.open(
        url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw FolderComparison.changed }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0 else { throw FolderComparison.changed }
      let entries = try await folder.listing()
      guard try FolderCopy.info(url).map(CopyNode.init) == CopyNode(info) else {
        throw FolderComparison.changed
      }
      return (entries, CopyNode(info))
    }
  }

  private static func folded(_ name: String) -> String {
    name.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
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
        pending.append(Step(relative: relative, destinationPresent: row.right != nil))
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
    progress: @Sendable (Int) async -> Void = { _ in }
  ) async throws -> Self {
    try await load(from: source, to: destination, excluding: nil, progress: progress)
  }

  private static func load(
    from source: ComparisonFolder, to destination: ComparisonFolder,
    excluding workspace: Entry?, progress: @Sendable (Int) async -> Void
  ) async throws -> Self {
    let a = source.generation
    let b = destination.generation
    let left = try await pinned(source)
    let right = try await pinned(destination)
    var result = Self(
      source: left, destination: right, sourceGeneration: a, destinationGeneration: b)
    var pending = [Step(relative: "", destinationPresent: true)]
    var cursor = 0
    while cursor < pending.count {
      try result.checkSessions()
      let step = pending[cursor]
      cursor += 1
      let (entries, from) = try await read(left, relative: step.relative)
      var (counterparts, to) =
        step.destinationPresent
        ? try await read(right, relative: step.relative) : ([], nil)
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
    let fresh = try await Self.load(from: source, to: destination)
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
    let fresh = try await Self.load(from: source, to: destination, excluding: workspace) { _ in }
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
