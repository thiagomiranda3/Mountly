import Foundation

// Most generated names are ASCII. Check these in place, without creating one
// normalized string per item. Delegate every Unicode case to Foundation.
struct NameFilter {
  private let term: String
  private let pattern: [UInt8]
  init(_ term: String) {
    self.term = term
    pattern = term.utf8.allSatisfy { $0 < 128 } ? term.utf8.map(Self.fold) : []
  }
  static func fold(_ byte: UInt8) -> UInt8 {
    (65...90).contains(byte) ? byte + 32 : byte
  }
  func matches(_ name: String) -> Bool {
    if term.isEmpty { return true }
    if let last = pattern.last,
      let result = name.utf8.withContiguousStorageIfAvailable({ bytes -> Bool? in
        guard bytes.allSatisfy({ $0 < 128 }) else { return nil }
        guard bytes.count >= pattern.count else { return false }
        let end = pattern.count - 1
        outer: for start in 0...(bytes.count - pattern.count)
        where Self.fold(bytes[start + end]) == last {
          for j in 0..<end where Self.fold(bytes[start + j]) != pattern[j] { continue outer }
          return true
        }
        return false
      }) ?? nil
    {
      return result
    }
    return name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
  }
}

/// A bounded slice of a directory or the local index. Parent paths are
/// retained only for the matching page when results span directories.
package struct SearchPage: Sendable {
  package let entries: [Entry]
  package let more: Bool
  package let total: Int
  var parents: [String]? = nil
  package struct Hit: Identifiable {
    package let parent: String
    package let item: Entry
    package var id: String { parent.appendingRemote(item.name) }
  }
  package func rows(in directory: String) -> [Hit] {
    entries.indices.map { Hit(parent: parents?[$0] ?? directory, item: entries[$0]) }
  }
}
extension Storage {
  @concurrent package func search(
    _ directory: String, query: String, skip: Int = 0, filter: SearchFilter = .init()
  ) async throws
    -> SearchPage
  {
    let items = try await finderList(directory)
    try Task.checkCancellation()
    return try Self.filtered(items, query: query, skip: skip, filter: filter)
  }
  static func filtered(
    _ items: some RandomAccessCollection<Entry>, query: String, skip: Int,
    filter: SearchFilter = .init()
  ) throws -> SearchPage {
    try Task.checkCancellation()
    let limit = 60
    var matches = [Entry]()
    var offset = max(skip, 0)
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if needle.isEmpty && !filter.active {
      let page = items.dropFirst(offset).prefix(limit)
      return SearchPage(
        entries: Array(page), more: page.endIndex < items.endIndex, total: items.count)
    }
    let matcher = SearchMatcher(needle, filter: filter, paths: false)
    for (i, item) in items.enumerated() {
      if i.isMultiple(of: 256) { try Task.checkCancellation() }
      guard matcher.matches(item.name, directory: item.directory) else { continue }
      if offset > 0 {
        offset -= 1
        continue
      }
      if matches.count == limit {
        return SearchPage(entries: matches, more: true, total: items.count)
      }
      matches.append(item)
    }
    return SearchPage(entries: matches, more: false, total: items.count)
  }
}
extension Bridge {
  @concurrent package func searchIndex(
    _ query: String, skip: Int = 0, filter: SearchFilter = .init()
  ) async throws -> SearchPage {
    guard let image, edits == nil else { throw Failure(L("Operação indisponível."), 405) }
    return try image.searchIndex(query, skip: skip, filter: filter)
  }

  /// Resolve the current page only when revealing an item. Paths stored in
  /// search results and copy operations always refer to the real server.
  @concurrent package func finderPath(_ path: String) async throws -> String {
    if let image {
      guard let name = try pathParts(path).last else {
        throw Failure(L("Item não encontrado."), 404)
      }
      if let catalog = image.catalog {
        let visible = try catalog.resolve(path).visible
        return image.container?.appendingRemote(visible) ?? visible
      }
      guard try image.list(parent(path)).contains(where: { $0.name == name }) else {
        throw Failure(L("Item não encontrado."), 404)
      }
      return image.container?.appendingRemote(path) ?? path
    }
    return try await storage.visiblePath(path, pages: pages)
  }
  @concurrent package func search(
    _ directory: String, query: String, skip: Int = 0, filter: SearchFilter = .init()
  ) async throws
    -> SearchPage
  {
    if let catalog = image?.catalog {
      return try catalog.search(query, in: directory, skip: skip, filter: filter)
    }
    if let image {
      return try Storage.filtered(image.list(directory), query: query, skip: skip, filter: filter)
    }
    let items = try await storage.finderList(directory)
    try Task.checkCancellation()
    return try Storage.filtered(
      pages.visible(items, in: directory), query: query, skip: skip, filter: filter)
  }
}
