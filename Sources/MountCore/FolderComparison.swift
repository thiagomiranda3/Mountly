import Foundation

/// Comparison always takes complete listings. A search page, a previously
/// cached page of the local image or a failed list cannot establish absence.
package enum ComparisonFolder: Sendable {
  case local(URL)
  case remote(Storage, String)

  package var label: String {
    switch self {
    case .local(let url): return url.path
    case .remote(let storage, let path): return storage.profile.name + "/" + path
    }
  }

  func child(_ name: String) -> Self {
    switch self {
    case .local(let url): return .local(url.appendingPathComponent(name, isDirectory: true))
    case .remote(let storage, let path): return .remote(storage, path.appendingRemote(name))
    }
  }

  static func localEntry(_ url: URL) throws -> Entry {
    guard let value = try FolderCopy.info(url) else { throw FolderComparison.changed }
    return localEntry(url.lastPathComponent, value)
  }

  static func localEntry(_ name: String, _ value: stat) -> Entry {
    let kind = value.st_mode & S_IFMT
    // Never follow a link, open a device or wait on a named pipe.
    guard kind == S_IFDIR || kind == S_IFREG else {
      return Entry(name: name, etag: "unsupported")
    }
    let stamp =
      "\(value.st_dev)/\(value.st_ino)/\(value.st_ctimespec.tv_sec)/\(value.st_ctimespec.tv_nsec)"
    return Entry(
      name: name, directory: kind == S_IFDIR, size: value.st_size, etag: stamp)
  }

  func listing(refresh: Bool = true) async throws -> [Entry] {
    try Task.checkCancellation()
    switch self {
    case .local(let url):
      let before = try Self.localEntry(url)
      guard before.directory else { throw FolderComparison.changed }
      let names = try CheckedDirectory(url).verified()
      let items = try names.map { name -> Entry in
        try Task.checkCancellation()
        return try Self.localEntry(url.appendingPathComponent(name, isDirectory: false))
      }
      guard try Self.localEntry(url) == before else { throw FolderComparison.changed }
      return items
    case .remote(let storage, let path):
      let generation = storage.sessionGeneration
      if refresh { storage.refresh() }
      guard try await storage.stat(path).directory else { throw FolderComparison.changed }
      let items = try await storage.list(path)
      try storage.checkReadSession(generation)
      return items
    }
  }

  var generation: UInt64 {
    if case .remote(let storage, _) = self { return storage.sessionGeneration }
    return 0
  }

  func pinned() async throws -> ComparisonFolder {
    switch self {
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

  func contents(relative: String, onDevice expected: dev_t? = nil, matching entry: Entry? = nil)
    async throws -> (
    [Entry], CopyNode?
  ) {
    let folder = relative.isEmpty ? self : child(relative)
    switch folder {
    case .remote:
      return (try await folder.listing(refresh: false), nil)
    case .local(let url):
      let fd = Darwin.open(
        url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw FolderComparison.changed }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, expected == nil || expected == info.st_dev
      else { throw FolderComparison.changed }
      if let entry, Self.localEntry(entry.name, info) != entry { throw FolderComparison.changed }
      let entries = try await folder.listing()
      guard let current = try FolderCopy.info(url), CopyNode(current) == CopyNode(info),
        entry.map({ Self.localEntry($0.name, current) == $0 }) ?? true
      else {
        throw FolderComparison.changed
      }
      return (entries, CopyNode(info))
    }
  }
}

package struct FolderComparison: Sendable {
  static var changed: Failure { Failure(L("A pasta mudou. Atualize a comparação."), 412) }
  package enum State: Sendable, CaseIterable {
    case onlyLeft, onlyRight, different, unknown, identical
  }
  package struct Row: Identifiable, Sendable {
    package let id: String
    let left: Entry?, right: Entry?
    package let state: State
    package var descend: Bool { left?.directory == true && right?.directory == true }
    package var canCheck: Bool {
      state == .unknown && !descend && left?.etag != "unsupported" && right?.etag != "unsupported"
    }
  }
  package let left: ComparisonFolder, right: ComparisonFolder
  package let rows: [Row]
  private struct Snapshot: Sendable {
    let first: UInt64, second: UInt64
    let source: CopyNode?, destination: CopyNode?
  }
  // A merge used only to classify names has no authority to read files.
  private var snapshot: Snapshot?

  @concurrent package static func load(_ left: ComparisonFolder, _ right: ComparisonFolder)
    async throws -> Self
  {
    let a = left.generation
    let b = right.generation
    let source = try await left.pinned()
    let destination = try await right.pinned()
    let (first, parent) = try await source.contents(relative: "")
    let (second, target) = try await destination.contents(relative: "")
    guard a == left.generation && b == right.generation else { throw changed }
    var comparison = try merge(source, destination, first, second)
    comparison.snapshot = Snapshot(first: a, second: b, source: parent, destination: target)
    return comparison
  }
  static func merge(
    _ left: ComparisonFolder, _ right: ComparisonFolder, _ first: [Entry], _ second: [Entry]
  ) throws -> Self {
    _ = try Listing.checked(first)
    _ = try Listing.checked(second)
    var others = Dictionary(uniqueKeysWithValues: second.map { ($0.name, $0) })
    var rows = [Row]()
    for item in first {
      try Task.checkCancellation()
      let match = others.removeValue(forKey: item.name)
      let state: State
      if let match {
        if item.etag == "unsupported" || match.etag == "unsupported" {
          state = .unknown
        } else if item.directory != match.directory || (!item.directory && item.size != match.size)
        {
          state = .different
        } else {
          state = .unknown
        }
      } else {
        state = .onlyLeft
      }
      rows.append(Row(id: item.name, left: item, right: match, state: state))
    }
    for entry in others.values {
      rows.append(Row(id: entry.name, left: nil, right: entry, state: .onlyRight))
    }
    rows.sort { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
    return Self(left: left, right: right, rows: rows)
  }

  package func children(_ row: Row) -> (ComparisonFolder, ComparisonFolder)? {
    guard row.descend, let a = row.left, let b = row.right else { return nil }
    return (left.child(a.name), right.child(b.name))
  }
  @concurrent package func check(_ row: Row) async throws -> State {
    guard let snapshot, row.canCheck, let a = row.left, let b = row.right else {
      throw Self.changed
    }
    let pair = ComparisonPair(
      source: .init(folder: left, node: snapshot.source, generation: snapshot.first, entry: a),
      target: .init(
        folder: right, node: snapshot.destination, generation: snapshot.second, entry: b))
    return try await pair.identical() ? .identical : .different
  }
}
