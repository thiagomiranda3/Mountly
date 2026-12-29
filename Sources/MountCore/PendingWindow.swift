import Foundation

/// To get the first page, keep only the newest entries. To get the last
/// page, keep only the oldest. For an interior page take the shorter end.
/// The root of this heap is the least useful retained item. Popping from
/// that edge yields the requested page without sorting all the other rows.
struct PendingWindow {
  struct Item {
    let name: String
    let created: Date
    let directory: Bool

    func precedes(_ other: Item) -> Bool {
      if created != other.created { return created > other.created }
      if name != other.name { return name < other.name }
      return name.utf8.lexicographicallyPrecedes(other.name.utf8)
    }
  }

  let index: Int
  let size: Int
  private let newest: Bool
  private let capacity: Int
  private var entries = [Item]()

  init(total: Int, index: Int, limit: Int) {
    self.index = min(max(index, 0), max(0, total - 1) / limit)
    let start = self.index * limit
    size = min(total - start, limit)
    let prefix = start + size
    let suffix = total - start
    newest = prefix <= suffix
    capacity = min(prefix, suffix)
    entries.reserveCapacity(capacity)
  }

  private func better(_ a: Item, _ b: Item) -> Bool {
    newest ? a.precedes(b) : b.precedes(a)
  }

  mutating func insert(_ item: Item) {
    if entries.count < capacity {
      var i = entries.count
      entries.append(item)
      while i > 0 {
        let parent = (i - 1) / 2
        if !better(entries[parent], item) { break }
        entries[i] = entries[parent]
        i = parent
      }
      entries[i] = item
    } else if let worst = entries.first, better(item, worst) {
      replaceRoot(with: item)
    }
  }

  private mutating func replaceRoot(with item: Item) {
    var i = 0
    while i < entries.count / 2 {
      var child = i * 2 + 1
      if child + 1 < entries.count && better(entries[child], entries[child + 1]) {
        child += 1
      }
      if !better(item, entries[child]) { break }
      entries[i] = entries[child]
      i = child
    }
    entries[i] = item
  }

  mutating func take() throws -> [Item] {
    guard entries.count == capacity else { throw Journal.unavailable }
    var page = [Item]()
    page.reserveCapacity(size)
    for _ in 0..<size {
      page.append(entries[0])
      let last = entries.removeLast()
      if !entries.isEmpty { replaceRoot(with: last) }
    }
    if newest { page.reverse() }
    return page
  }
}

extension Journal {
  static func page(
    _ id: UUID, index: Int, limit: Int, base: URL,
    read: (Int32, (PendingWindow.Item) throws -> Void) throws -> Bool = PendingAttributes.read
  ) throws -> (rows: [URL], index: Int, total: Int) {
    try page(
      in: base.appendingPathComponent(id.uuidString, isDirectory: true), index: index,
      limit: limit, read: read)
  }

  /// Both journals and recovery copies use one private folder per record.
  /// Read only directory attributes until the requested window is known.
  static func page(
    in directory: URL, index: Int, limit: Int,
    read: (Int32, (PendingWindow.Item) throws -> Void) throws -> Bool = PendingAttributes.read
  ) throws -> (rows: [URL], index: Int, total: Int) {
    try Task.checkCancellation()
    guard limit > 0 else { throw unavailable }
    let base = directory.deletingLastPathComponent()
    guard let root = try checkedDirectory(at: base.path),
      let initial = try checkedDirectory(at: directory.path)
    else { return ([], 0, 0) }
    do {
      let total = try CheckedDirectory.count(directory, initial: initial) {
        pendingItem($0, in: directory)
      }
      var window = PendingWindow(total: total, index: index, limit: limit)
      var found = 0
      func add(_ item: PendingWindow.Item) throws {
        found += 1
        guard found <= total else { throw unavailable }
        window.insert(item)
      }
      let bulk = try CheckedDirectory.withDirectory(directory, initial: initial) {
        try read($0, add)
      }
      if !bulk {
        // Some providers lack birth times even after returning valid
        // pages. Never combine partial bulk results with the new listing.
        window = PendingWindow(total: total, index: index, limit: limit)
        found = 0
        try CheckedDirectory.details(directory, initial: initial) { name, info in
          if name == ".DS_Store", info.st_mode & S_IFMT == S_IFREG { return }
          let time = info.st_birthtimespec
          let created = Date(
            timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
          try add(.init(name: name, created: created, directory: info.st_mode & S_IFMT == S_IFDIR))
        }
      }
      guard found == total, let current = try checkedDirectory(at: base.path),
        CopyNode(current) == CopyNode(root)
      else { throw unavailable }
      let rows = try window.take().map {
        directory.appendingPathComponent($0.name, isDirectory: $0.directory)
      }
      return (rows, window.index, total)
    } catch is CancellationError { throw CancellationError() } catch { throw unavailable }
  }
}
