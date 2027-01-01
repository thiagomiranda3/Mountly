import CryptoKit
import Foundation

/// Immutable, read-only remote namespace. Keep just a page map and the directory
/// tree in RAM. Only a complete build may be handed to DiskImages.
final class LargeCatalog: Sendable {
  struct Folder: Sendable {
    let path: String
    let bytes: Int
    let range: Range<Int>
    let count: Int
    let listedAt: ContinuousClock.Instant?
  }
  struct Page: Sendable {
    let slice: CatalogFile.Slice
    let folder: String
    let count: Int
    let first: String
    let last: String
    let directoryBytes: Int
    let longestName: Int
    static func write(_ items: [Entry], folder: String, to file: CatalogFile) throws -> Page {
      let slice = try file.append(CatalogCodec.pack(items))
      let keys = items.lazy.map(\.name)
      guard let first = keys.min(), let last = keys.max() else { throw CatalogFile.damaged }
      return Page(
        slice: slice, folder: folder, count: items.count, first: first, last: last,
        directoryBytes: items.reduce(0) { $0 + ExFAT.recordSize($1) },
        longestName: keys.map { $0.utf8.count }.max() ?? 0)
    }
  }
  // Only the Finder sees these groups. Their internal paths start with a
  // slash, which cannot be the first byte of a canonical remote path.
  struct Group: Sendable {
    let id: String
    let entry: Entry
    let bytes: Int
  }
  static let groupSize = 4096
  static let directLimit = 16_384
  let groups: [String: [Group]]
  let pageRanges: [String: Range<Int>]
  static let limit = 1_000_000
  let file: CatalogFile
  let pages: [Page]
  let folders: [Folder]
  let bytes: Int
  let count: Int
  let generation: UInt64
  private let paths: [String: Int]

  private init(
    file: CatalogFile, pages: [Page], folders: [Folder], bytes: Int, count: Int, generation: UInt64,
    grouped: Bool
  ) throws {
    self.file = file
    self.pages = pages
    self.folders = folders
    self.bytes = bytes
    self.count = count
    self.generation = generation
    var known = [String: Int]()
    for (i, folder) in folders.enumerated() {
      guard known.updateValue(i, forKey: folder.path) == nil else { throw CatalogFile.damaged }
    }
    paths = known
    var split = [String: [Group]]()
    var ranges = [String: Range<Int>]()
    var extra = [String: (bytes: Int, depth: Int)]()
    for folder in folders {
      let lower = folder.range.lowerBound
      if grouped && folder.count > Self.directLimit {
        let step = Self.groupSize / CatalogCodec.pageSize
        var children = [Group]()
        for start in stride(from: lower, to: folder.range.upperBound, by: step) {
          let first = (start - lower) * CatalogCodec.pageSize
          let last = min(first + Self.groupSize, folder.count)
          let name = L("Itens") + String(format: " %07d-%07d", first + 1, last)
          let id = "/" + String(start)
          let range = start..<min(start + step, folder.range.upperBound)
          let bytes = pages[range].reduce(0) { $0 + $1.directoryBytes }
          children.append(Group(id: id, entry: Entry(name: name, directory: true), bytes: bytes))
          ranges[id] = range
        }
        split[folder.path] = children
      } else {
        ranges[folder.path] = folder.range
      }
      var overhead = extra[parent(folder.path)] ?? (bytes: 0, depth: 0)
      if let group = split[folder.path]?.first {
        overhead.bytes += group.entry.name.utf8.count + 1
        overhead.depth += 1
      } else if folder.path.isEmpty && folder.bytes > 256 << 10 {
        overhead.bytes += L("Arquivos").utf8.count + 1
        overhead.depth += 1
      }
      extra[folder.path] = overhead
      if !folder.range.isEmpty {
        let longest = pages[folder.range].map(\.longestName).max() ?? 0
        let components = try pathParts(folder.path)
        guard components.count + overhead.depth + 1 <= 128 else {
          throw Compatibility.failure(
            L("Limite de 128 componentes no caminho."), at: folder.path, network: false)
        }
        guard
          folder.path.utf8.count + (folder.path.isEmpty ? 0 : 1) + longest + overhead.bytes <= 4096
        else {
          throw Compatibility.failure(
            L("Caminho acima de 4.096 bytes."), at: folder.path, network: false)
        }
      }
    }
    groups = split
    pageRanges = ranges
  }

  func folder(_ path: String) throws -> Folder {
    guard let index = paths[path] else { throw Failure(L("Item não encontrado."), 404) }
    return folders[index]
  }

  func entries(_ index: Int) throws -> [Entry] {
    let page = pages[index]
    return try CatalogCodec.unpack(file.read(page.slice), count: page.count)
  }

  /// Names may be out of order on compatible services and common prefixes
  /// need not come before the objects. Bounds are only a negative filter.
  private func find(in path: String, name: String) throws -> (Entry, Int)? {
    for index in try folder(path).range {
      let page = pages[index]
      if name < page.first || name > page.last { continue }
      try Task.checkCancellation()
      if let entry = try entries(index).first(where: { $0.name == name }) { return (entry, index) }
    }
    return nil
  }

  func resolve(_ path: String) throws -> (path: String, entry: Entry, visible: String) {
    var result = ""
    var visible = ""
    var current = Entry.root
    for name in try pathParts(path) {
      guard current.directory, let found = try find(in: result, name: name) else {
        throw Failure(L("Item não encontrado."), 404)
      }
      if let groups = groups[result] {
        let position = found.1 - (try folder(result).range.lowerBound)
        visible = visible.appendingRemote(
          groups[position / (Self.groupSize / CatalogCodec.pageSize)].entry.name)
      }
      current = found.0
      result = result.appendingRemote(current.name)
      visible = visible.appendingRemote(current.name)
    }
    return (result, current, visible)
  }

  /// Parse display hints without disk access. A selection must additionally
  /// resolve back to the same group before it can be used in any operation.
  func ungroup(_ visible: String) -> String? {
    guard let parts = try? pathParts(visible), !parts.isEmpty,
      parts.joined(separator: "/").utf8.elementsEqual(visible.utf8)
    else { return nil }
    var result = ""
    var index = 0
    while index < parts.count {
      if let groups = groups[result] {
        guard groups.contains(where: { $0.entry.name == parts[index] }), index + 1 < parts.count
        else { return nil }
        index += 1
      }
      result = result.appendingRemote(parts[index])
      index += 1
    }
    return result
  }

  @concurrent func remotePath(_ visible: String) async throws -> String {
    guard let remote = ungroup(visible) else { throw Failure(L("Selecione um arquivo.")) }
    let value = try resolve(remote)
    guard value.visible == visible else { throw Failure(L("Item não encontrado."), 404) }
    return value.path
  }

  func search(_ query: String, in path: String? = nil, skip: Int, filter: SearchFilter = .init())
    throws -> SearchPage
  {
    try Task.checkCancellation()
    let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if path == nil && text.isEmpty && !filter.active {
      return SearchPage(entries: [], more: false, total: 0)
    }
    let selected = try path.map { try folder($0) }
    let matcher = SearchMatcher(text, filter: filter, paths: path == nil)
    let offset = max(0, skip)
    var found = [Entry]()
    var parents = [String]()
    var total = 0
    for id in selected?.range ?? pages.indices {
      try Task.checkCancellation()
      let page = pages[id]
      if text.isEmpty && !filter.active && total + page.count <= offset {
        total += page.count
        continue
      }
      for (index, entry) in try entries(id).enumerated() {
        if index.isMultiple(of: 256) { try Task.checkCancellation() }
        guard matcher.matches(entry.name, directory: entry.directory, in: page.folder) else {
          continue
        }
        if total >= offset {
          if found.count < 60 {
            found.append(entry)
            parents.append(page.folder)
          } else if let selected {
            return SearchPage(entries: found, more: true, total: selected.count)
          }
        }
        total += 1
      }
    }
    return SearchPage(
      entries: found, more: total - offset > found.count, total: selected?.count ?? total,
      parents: path == nil ? parents : nil)
  }

  @concurrent static func build(
    _ storage: Storage, limit: Int = limit, session: UInt64? = nil, journalRoot: URL = Journal.root,
    progress: (@Sendable (Int) async -> Void)? = nil
  ) async throws -> LargeCatalog {
    guard storage.profile.usesLargeCatalog, (1...Self.limit).contains(limit) else {
      throw Failure(L("Operação indisponível."), 405)
    }
    let generation = session ?? storage.sessionGeneration
    try storage.checkReadSession(generation)
    let scratch = try CatalogFile(keepFree: storage.catalogReserve)
    var pages = [Page]()
    var pending = [""]
    var folders = [Folder]()
    var bytes = 0
    var count = 0
    var metadata = 0
    // Charge the original listing to the input limit, including any
    // authenticated empty reservations omitted from the mounted snapshot.
    let reservations =
      storage.profile.kind == .s3
      ? nil
      : FinderReservations(profile: storage.profile, root: journalRoot)
    var inspected = 0
    var requests = 0
    var lastReport = ContinuousClock.now
    while let path = pending.popLast() {
      var names: CatalogNames?
      var tokens = Set<SHA256.Digest>()
      var cursor = ""
      var buffer = [Entry]()
      let start = pages.count
      let priorCount = count
      var directoryBytes = path.isEmpty ? 96 : 0
      func flush() throws {
        guard !buffer.isEmpty else { return }
        pages.append(try Page.write(buffer, folder: path, to: scratch))
        buffer.removeAll(keepingCapacity: true)
      }
      func collect(_ all: [Entry]) throws {
        inspected += all.count
        guard inspected <= limit else {
          throw Compatibility.failure(
            L("O catálogo excede o limite de um milhão de itens."), at: path, network: false)
        }
        let items = reservations?.visible(all, in: path) ?? all
        if storage.profile.kind == .s3 {
          _ = try Listing.checked(items, in: path)
          try ExFAT.validate(items, in: path)
        }
        for (i, item) in items.enumerated() {
          if i.isMultiple(of: 128) { try Task.checkCancellation() }
          try names?.check(item.name, folder: path)
          guard path.utf8.count + (path.isEmpty ? 0 : 1) + item.name.utf8.count <= 4096 else {
            throw Compatibility.failure(
              L("Caminho acima de 4.096 bytes."), at: path.appendingRemote(item.name),
              network: false)
          }
          if item.directory {
            let child = path.appendingRemote(item.name)
            guard folders.count + pending.count < 4095 else {
              throw Compatibility.failure(L("Limite de 4.096 pastas no disco."), at: child)
            }
            pending.append(child)
          } else {
            guard storage.profile.kind != .s3 || item.versioned else {
              throw Compatibility.failure(
                L("O servidor não identificou a versão deste arquivo."),
                at: path.appendingRemote(item.name))
            }
            guard item.size <= (16 << 40) - bytes else {
              throw Compatibility.failure(
                L("Limite de 16 TiB no disco."), at: path.appendingRemote(item.name))
            }
            bytes += Int(item.size)
          }
          directoryBytes += ExFAT.recordSize(item)
          guard directoryBytes <= 240 << 20 else {
            throw Compatibility.failure(
              L("A pasta excede o limite de 240 MiB de metadados."), at: path, network: false)
          }
          guard metadata + directoryBytes <= 256 << 20 else {
            throw Compatibility.failure(
              L("O catálogo excede o limite de 256 MiB de metadados."), at: path, network: false)
          }
          count += 1
          buffer.append(item)
          if buffer.count == CatalogCodec.pageSize { try flush() }
        }
      }
      let listedAt: ContinuousClock.Instant?
      if storage.profile.kind == .s3 {
        listedAt = nil
        repeat {
          try Task.checkCancellation()
          requests += 1
          guard requests <= 40_000 else { throw Failure(L("Listagem incompleta ou ambígua.")) }
          if requests.isMultiple(of: 8) { try scratch.checkSpace() }
          let (items, next) = try await storage.catalogPage(
            path, cursor: cursor,
            count: min(1000, limit - count + 1), generation: generation)
          if !next.isEmpty {
            guard tokens.insert(SHA256.hash(data: Data(next.utf8))).inserted else {
              throw Failure(L("Página repetida."))
            }
            if names == nil { names = try CatalogNames() }
          }
          cursor = next
          try collect(items)
          if let progress, lastReport.duration(to: .now) >= .milliseconds(350) {
            await progress(count)
            lastReport = .now
          }
        } while !cursor.isEmpty
      } else {
        let response = try await storage.catalogBody(path, generation: generation)
        listedAt = .now
        try response.pages(
          in: path, limit: limit - inspected,
          check: {
            try Task.checkCancellation()
            try storage.checkReadSession(generation)
          }, append: collect)
        if let progress, lastReport.duration(to: .now) >= .milliseconds(350) {
          await progress(count)
          lastReport = .now
        }
      }
      try flush()
      metadata += directoryBytes
      folders.append(
        Folder(
          path: path, bytes: max(32, directoryBytes), range: start..<pages.count,
          count: count - priorCount, listedAt: listedAt))
    }
    await progress?(count)
    try Task.checkCancellation()
    try storage.checkReadSession(generation)
    return try LargeCatalog(
      file: scratch, pages: pages, folders: folders, bytes: bytes, count: count,
      generation: generation, grouped: storage.profile.groupLargeFolders != false)
  }
}
