import Foundation

/// Keep WebDAV enumerations bounded. A single large response can tie up
/// webdavfs_agent and other volume operations even when streamed in chunks.
/// These names exist only in the bridge namespace, never on the server.
struct FolderPages: Sendable {
  let prefix: String
  private let mount: UUID
  private let reservations: FinderReservations?
  private let cache: DirectoryCache?
  init(reservations: FinderReservations? = nil, cache: DirectoryCache? = nil) {
    let id = UUID()
    mount = id
    prefix = "Mountly-" + id.uuidString.prefix(8) + " "
    self.reservations = reservations
    self.cache = cache
  }
  func visible(_ items: [Entry], in path: String) -> FinderDirectory {
    let listing = cache?.largeListing(for: path, matching: items)
    guard let reservations else {
      return FinderDirectory(entries: items, offsets: nil, names: listing?.index)
    }
    let offsets: [Int]?
    if let index = listing?.finderIndex {
      offsets = index.offsets(mount: mount, path: path) { reservations.offsets(items, in: path) }
    } else {
      offsets = reservations.offsets(items, in: path)
    }
    return FinderDirectory(entries: items, offsets: offsets, names: listing?.index)
  }
  static let limit = 5000
  static let size = 2000
  func name(_ start: Int, _ count: Int) -> String {
    prefix + String(format: "%06d-%06d", start + 1, min(count, start + Self.size))
  }
  func entries(_ remote: FinderDirectory) -> [Entry] {
    guard remote.count > Self.limit else { return remote.materialized }
    return stride(from: 0, to: remote.count, by: Self.size).map {
      Entry(name: name($0, remote.count), directory: true)
    }
  }
  func page(_ component: String, items: FinderDirectory) throws -> Slice<FinderDirectory> {
    guard items.count > Self.limit, component.hasPrefix(prefix),
      let first = Int(component.dropFirst(prefix.count).prefix(6)), first >= 1,
      first <= items.count,
      (first - 1) % Self.size == 0, name(first - 1, items.count) == component
    else { throw Failure(L("Item não encontrado."), 404) }
    return items[(first - 1)..<min(items.count, first - 1 + Self.size)]
  }
  func contains(_ path: String) -> Bool {
    path.contains(prefix) && path.remoteParts.contains { $0.hasPrefix(prefix) }
  }
}

extension Bridge {
  struct Resolution {
    var path: String
    var page: Entry?
    var items: Slice<FinderDirectory>?
  }
  func resolve(_ visible: String, browsing: Bool = false) async throws -> Resolution {
    guard pages.contains(visible) else { return Resolution(path: visible) }
    var result = Resolution(path: "")
    for part in try pathParts(visible) {
      if let slice = result.items {
        guard slice.containsName(part) else {
          throw Failure(L("Item não encontrado."), 404)
        }
        result.page = nil
        result.items = nil
        result.path = result.path.appendingRemote(part)
      } else if part.hasPrefix(pages.prefix) {
        let directory =
          try await browsing
          ? storage.finderList(result.path) : storage.list(result.path)
        result.items = try pages.page(part, items: pages.visible(directory, in: result.path))
        result.page = Entry(name: part, directory: true)
      } else {
        result.path = result.path.appendingRemote(part)
      }
    }
    return result
  }
  /// Resolve display hints without consulting the server. Synthetic WebDAV
  /// pages require a listing to resolve safely, so leave them unmarked.
  package func indicatorPath(_ visible: String) -> String? {
    guard let parts = try? pathParts(visible), !parts.isEmpty,
      parts.joined(separator: "/").utf8.elementsEqual(visible.utf8)
    else { return nil }
    if let container = image?.container {
      guard parts.count > 1, parts.first?.utf8.elementsEqual(container.utf8) == true else {
        return nil
      }
      let path = parts.dropFirst().joined(separator: "/")
      if let catalog = image?.catalog { return catalog.ungroup(path) }
      return path
    }
    if let catalog = image?.catalog { return catalog.ungroup(visible) }
    return image == nil && pages.contains(visible) ? nil : visible
  }

  /// FSEvents reports names relative to the disk, including the optional
  /// root folder used by large exFAT directories.
  package func draftKey(_ path: String) -> String {
    image?.container?.appendingRemote(path) ?? path
  }

  package func remotePath(_ visible: String) async throws -> String {
    if let image {
      let parts = try pathParts(visible)
      if let container = image.container {
        guard parts.first == container, parts.count > 1 else {
          throw Failure(L("Selecione um arquivo."))
        }
        let path = parts.dropFirst().joined(separator: "/")
        if let catalog = image.catalog { return try await catalog.remotePath(path) }
        return path
      }
      if let catalog = image.catalog { return try await catalog.remotePath(visible) }
      return visible
    }
    let result = try await resolve(visible)
    guard result.page == nil else { throw Failure(L("Selecione um arquivo.")) }
    return result.path
  }
}
