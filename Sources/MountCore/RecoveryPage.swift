import Foundation

extension EditSession {
  #if DEBUG
    /// Populate only the smoke test's disposable workspace, without a mount.
    @concurrent package static func previewHistory(_ storage: Storage) async throws -> EditSession {
      let folder = directory(storage.profile.id)
      guard CommandLine.arguments.contains("--smoke-test"),
        root.deletingLastPathComponent().standardizedFileURL.path
          == URL.temporaryDirectory.standardizedFileURL.path,
        !FileManager.default.fileExists(atPath: folder.path)
      else { throw Failure("Missing isolated recovery directory") }
      let session = try EditSession(storage: storage, base: root, journals: Journal.root)
      let source = folder.appending(path: "Example")
      try Data("local".utf8).write(to: source, options: .withoutOverwriting)
      let hash = try fileDigest(source)
      for i in 1...25 {
        try await session.preserve(
          "Design/Arquivos de teste/Document \(i).txt", source: source, expected: hash)
      }
      return session
    }
  #endif

  package struct RecoveryPage: Sendable {
    package static let limit = 12

    package struct Row: Identifiable, Sendable {
      package let id: URL
      package let copy: RecoveryCopy?
    }

    package let rows: [Row]
    package let index: Int
    package let total: Int
    package let bytes: Int64?
    package let incomplete: Bool
    package var first: Int { total == 0 ? 0 : index * Self.limit + 1 }
    package var last: Int { index * Self.limit + rows.count }

    /// Keep only names of matching folders while paging a particular search.
    /// The visible receipts are reopened and actions revalidate each selection.
    fileprivate struct Search: Sendable {
      let owner: UUID
      let directory: CheckedDirectory.Identity
      let query: String
      let names: [String]
      let bytes: Int64?
      let incomplete: Bool
    }
    fileprivate let search: Search?

    #if DEBUG
      @TaskLocal static var opening: (@Sendable (URL) throws -> Void)?
    #endif
  }

  /// The first page doesn't need a manifest, a background scan or a
  /// persistent database. Only an explicit search or size request reads all
  /// receipts. Never put that work behind a long copy on the same volume.
  package func recoveryPage(
    index: Int = 0, matching query: String = "", measure: Bool = false,
    previous: RecoveryPage? = nil
  ) async throws -> RecoveryPage {
    try await RecoveryIO.readCopy(on: recoveryCatalogWorker) {
      try self.readRecoveryPage(index: index, query: query, measure: measure, previous: previous)
    }
  }

  nonisolated private func readRecoveryPage(
    index: Int, query: String, measure: Bool, previous: RecoveryPage?
  ) throws -> RecoveryPage {
    let root = recoveryFolder
    guard try Journal.checkedDirectory(at: directory.path) != nil,
      let initial = try Journal.checkedDirectory(at: root.path)
    else {
      return RecoveryPage(rows: [], index: 0, total: 0, bytes: 0, incomplete: false, search: nil)
    }
    let dates = ISO8601DateFormatter()
    let limit = RecoveryPage.limit
    let page: (rows: [URL], index: Int, total: Int)
    let search: RecoveryPage.Search?
    if query.isEmpty && !measure {
      search = nil
      page = try Journal.page(in: root, index: index, limit: limit)
    } else {
      let selection: RecoveryPage.Search
      if let prior = previous?.search, prior.owner == identity,
        prior.query.utf8.elementsEqual(query.utf8),
        try prior.directory == CheckedDirectory.Identity(initial)
      {
        selection = prior
      } else {
        selection = try searchRecovery(initial, query: query, dates: dates)
      }
      search = selection
      let count = selection.names.count
      let position = min(max(index, 0), max(0, count - 1) / limit)
      let names = selection.names.dropFirst(position * limit).prefix(limit)
      page = (names.map { root.appendingPathComponent($0, isDirectory: true) }, position, count)
    }
    return try CheckedDirectory.withDirectory(root, initial: initial) { _ in
      var incomplete = search?.incomplete ?? false
      var bytes: Int64? = 0
      let rows = try page.rows.map { dir in
        var item = try recoveryEntry(dir, dates: dates)
        if let copy = item, !query.isEmpty, !copy.path.localizedCaseInsensitiveContains(query) {
          item = nil
        }
        if let item {
          bytes = Self.addSize(item.bytes, to: bytes)
        } else {
          incomplete = true
        }
        return RecoveryPage.Row(id: dir, copy: item)
      }
      let sum = page.total == rows.count ? bytes : search?.bytes
      return RecoveryPage(
        rows: rows, index: page.index, total: page.total, bytes: incomplete ? nil : sum,
        incomplete: incomplete, search: search)
    }
  }

  private static func addSize(_ size: Int64, to total: Int64?) -> Int64? {
    guard let total, size >= 0, size <= Int64.max - total else { return nil }
    return total + size
  }

  nonisolated private func searchRecovery(
    _ initial: stat, query: String, dates: ISO8601DateFormatter
  ) throws -> RecoveryPage.Search {
    let root = recoveryFolder
    var matches = [PendingWindow.Item]()
    var bytes: Int64? = 0
    var incomplete = false
    try CheckedDirectory.details(root, initial: initial) { name, state in
      if name == ".DS_Store", state.st_mode & S_IFMT == S_IFREG { return }
      try autoreleasepool {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        if let item = try recoveryEntry(dir, dates: dates) {
          guard query.isEmpty || item.path.localizedCaseInsensitiveContains(query) else { return }
          bytes = Self.addSize(item.bytes, to: bytes)
        } else {
          incomplete = true
          guard query.isEmpty else { return }
        }
        let time = state.st_birthtimespec
        let created = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        matches.append(.init(name: name, created: created, directory: true))
      }
    }
    try Task.checkCancellation()
    matches.sort { $0.precedes($1) }
    try Task.checkCancellation()
    return RecoveryPage.Search(
      owner: identity, directory: try CheckedDirectory.Identity(initial), query: query,
      names: matches.map(\.name), bytes: bytes, incomplete: incomplete)
  }
}
