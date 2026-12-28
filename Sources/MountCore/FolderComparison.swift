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

  fileprivate func child(_ name: String) -> Self {
    switch self {
    case .local(let url): return .local(url.appendingPathComponent(name, isDirectory: true))
    case .remote(let storage, let path): return .remote(storage, path.appendingRemote(name))
    }
  }

  private static func localEntry(_ url: URL) throws -> Entry {
    guard let value = try FolderCopy.info(url) else { throw FolderComparison.changed }
    let kind = value.st_mode & S_IFMT
    // Never follow a link, open a device or wait on a named pipe.
    guard kind == S_IFDIR || kind == S_IFREG else {
      return Entry(name: url.lastPathComponent, etag: "unsupported")
    }
    let stamp =
      "\(value.st_dev)/\(value.st_ino)/\(value.st_ctimespec.tv_sec)/\(value.st_ctimespec.tv_nsec)"
    return Entry(
      name: url.lastPathComponent, directory: kind == S_IFDIR, size: value.st_size, etag: stamp)
  }

  fileprivate func listing() async throws -> [Entry] {
    try Task.checkCancellation()
    switch self {
    case .local(let url):
      let before = try Self.localEntry(url)
      guard before.directory else { throw FolderComparison.changed }
      let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
      let items = try names.map { name -> Entry in
        try Task.checkCancellation()
        return try Self.localEntry(url.appendingPathComponent(name, isDirectory: false))
      }
      guard try Self.localEntry(url) == before else { throw FolderComparison.changed }
      return items
    case .remote(let storage, let path):
      let generation = storage.sessionGeneration
      storage.refresh()
      guard try await storage.stat(path).directory else { throw FolderComparison.changed }
      let items = try await storage.list(path)
      try storage.checkReadSession(generation)
      return items
    }
  }

  fileprivate var generation: UInt64 {
    if case .remote(let storage, _) = self { return storage.sessionGeneration }
    return 0
  }
  fileprivate func validate(_ expected: Entry, generation: UInt64) async throws {
    try Task.checkCancellation()
    let current: Entry
    switch self {
    case .local(let url):
      current = try Self.localEntry(url.appendingPathComponent(expected.name, isDirectory: false))
    case .remote(let storage, let path):
      try storage.checkReadSession(generation)
      storage.refresh()
      current = try await storage.stat(path.appendingRemote(expected.name))
      try storage.checkReadSession(generation)
    }
    guard current == expected, current.name.utf8.elementsEqual(expected.name.utf8),
      current.etag.utf8.elementsEqual(expected.etag.utf8)
    else { throw FolderComparison.changed }
  }

  fileprivate func digest(_ entry: Entry) async throws -> Data {
    try Task.checkCancellation()
    switch self {
    case .local(let url):
      return try fileDigest(url.appendingPathComponent(entry.name, isDirectory: false))
    case .remote(let storage, let path):
      let item = path.appendingRemote(entry.name)
      let hash = try await Data(storage.verifyUpload(item, entry: entry))
      if !entry.versioned && storage.profile.kind != .demo {
        guard try await Data(storage.verifyUpload(item, entry: entry)) == hash else {
          throw FolderComparison.changed
        }
      }
      return hash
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
    fileprivate let left: Entry?, right: Entry?
    package let state: State
    package var descend: Bool { left?.directory == true && right?.directory == true }
    package var canCheck: Bool {
      state == .unknown && !descend && left?.etag != "unsupported" && right?.etag != "unsupported"
    }
  }
  package let left: ComparisonFolder, right: ComparisonFolder
  package let rows: [Row]

  @concurrent package static func load(_ left: ComparisonFolder, _ right: ComparisonFolder)
    async throws -> Self
  {
    let a = left.generation
    let b = right.generation
    let first = try await left.listing()
    let second = try await right.listing()
    guard a == left.generation && b == right.generation else { throw changed }
    return try merge(left, right, first, second)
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
    guard row.canCheck, let a = row.left, let b = row.right else { throw Self.changed }
    let first = left.generation
    let second = right.generation
    try await left.validate(a, generation: first)
    let lhs = try await left.digest(a)
    try await right.validate(b, generation: second)
    let rhs = try await right.digest(b)
    try await right.validate(b, generation: second)
    try await left.validate(a, generation: first)
    guard first == left.generation && second == right.generation else { throw Self.changed }
    try Task.checkCancellation()
    return lhs == rhs ? .identical : .different
  }
}
