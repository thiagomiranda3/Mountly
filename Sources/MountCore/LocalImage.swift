import Foundation

/// A fixed layout shared by read-only and shadow-backed mounts. Only names, metadata and a sorted
/// extent index are retained. Neither the virtual capacity nor file contents
/// are allocated on the Mac. Image reads can span gaps or several files.
package struct LocalImage: Sendable, Codable {
  private enum CodingKeys: String, CodingKey {
    case directories, extents, hfsxV1, hfsxFromExFATV1, size, container
  }
  var originals: [String: Entry] {
    var result = [String: Entry]()
    for folder in directories where folder.path != "/" {
      for e in folder.items { result[folder.path.appendingRemote(e.name)] = e }
    }
    return result
  }
  func useOriginals(in folder: URL, sealed: Bool, offlineOnly: Bool = false) async {
    await reads.useOriginals(in: folder, sealed: sealed, offlineOnly: offlineOnly)
  }

  /// Generate a different base from the saved entries, without fetching a
  /// new catalogue. Its sector offsets are never combined with the old shadow.
  func expanded(label: String, to capacity: EditCapacity, upgrading: Bool = false) throws
    -> LocalImage
  {
    let folders = directories.filter { $0.path != "/" }
    guard !folders.isEmpty, upgrading ? !isHFS : capacity != .standard else {
      throw Self.limitError
    }
    var entries = 0
    var total = 0
    for folder in folders {
      try Task.checkCancellation()
      entries += folder.items.count
      for entry in folder.items where !entry.directory {
        guard entry.size >= 0, entry.size <= (16 << 40) - total else { throw Self.limitError }
        total += Int(entry.size)
      }
    }
    if upgrading {
      // A stale profile cannot downgrade an expanded disk. Reconstruct
      // the exact exFAT geometry before choosing a new catalog.
      let prior = try ExFAT.Geometry(
        folders: folders, total: total, entries: entries, editing: true, capacity: capacity)
      guard prior.size == size else { throw DiskExpansion.damaged }
    }
    let replacement = try LocalImage(
      label: label, folders: folders, total: total, entries: entries,
      editing: true, capacity: capacity, savedContainer: container,
      savedHFS: upgrading || isHFS, exFATDates: upgrading || exFATDates)
    guard upgrading || replacement.size > size, replacement.container == container,
      replacement.isHFS == (upgrading || isHFS)
    else {
      throw Failure(L("Escolha uma capacidade maior que a atual."))
    }
    return replacement
  }
  struct Directory: Sendable, Codable {
    let path: String
    let items: [Entry]
    let bytes: Int
  }
  private enum Source: Sendable, Codable {
    case metadata(Data)
    case file(Int, Int)
    case indexPage(Int)
    case filePage(Int, Int)
  }
  private struct Extent: Sendable, Codable {
    let start: Int, end: Int
    let source: Source
  }
  private let reads = DiskReads(forImage: true)
  let directories: [Directory]
  private(set) var catalog: LargeCatalog?
  private var metadataFile: CatalogFile?
  private(set) var isHFS = false
  private var writableHFS = false
  // Conversion preserves the mounted timestamps without rounding the
  // original provider entries used to check a remote precondition.
  private(set) var exFATDates = false
  private var memoryOnly = false
  var fileSystem: String { isHFS ? "hfs" : "exfat" }
  private var spilled = [CatalogFile.Slice]()
  package func encode(to encoder: Encoder) throws {
    // Temporary file offsets are valid only during this read-only mount.
    guard catalog == nil, metadataFile == nil, spilled.isEmpty, !isHFS || writableHFS else {
      throw Self.limitError
    }
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(directories, forKey: .directories)
    // Older decoders must reject layouts they cannot compare correctly.
    // Even a reader that knows HFSX needs the two-second baseline of a
    // converted exFAT disk to avoid overlooking a same-size local edit.
    let layout: CodingKeys = exFATDates ? .hfsxFromExFATV1 : isHFS ? .hfsxV1 : .extents
    try values.encode(extents, forKey: layout)
    try values.encode(size, forKey: .size)
    try values.encodeIfPresent(container, forKey: .container)
  }

  // A menu command can identify an offline disk without instantiating
  // any of its entries, extents or read cache. The actual rebuild must
  // still validate the complete image under its session lock.
  struct StoredFormat: Decodable {
    let isHFS: Bool
    init(from decoder: Decoder) throws {
      isHFS = try LocalImage.layout(decoder.container(keyedBy: CodingKeys.self)) != .extents
    }
  }

  private static func layout(_ values: KeyedDecodingContainer<CodingKeys>) throws -> CodingKeys {
    let maps = [CodingKeys.extents, .hfsxV1, .hfsxFromExFATV1].filter(values.contains)
    guard maps.count == 1 else { throw CatalogFile.damaged }
    return maps[0]
  }

  package init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    directories = try values.decode([Directory].self, forKey: .directories)
    size = try values.decode(Int.self, forKey: .size)
    container = try values.decodeIfPresent(String.self, forKey: .container)
    let layout = try Self.layout(values)
    extents = try values.decode([Extent].self, forKey: layout)
    isHFS = layout != .extents
    writableHFS = isHFS
    exFATDates = layout == .hfsxFromExFATV1
    if isHFS {
      try validateSavedHFS()
    } else if extents.first?.start == 1024 {
      // The exFAT boot region always starts at byte zero.
      throw CatalogFile.damaged
    }
  }

  /// A persistent map is self-contained and already sealed by DiskState.
  /// Never attach a partial map or one referring to session-only pages.
  private func validateSavedHFS() throws {
    guard size >= EditCapacity.standard.bytes, size % HFSFormat.block == 0,
      !directories.isEmpty, let first = extents.first, let last = extents.last,
      first.start == 1024, last.start == size - 1024,
      case .metadata(let header) = first.source, case .metadata(let copy) = last.source,
      copy == header, HFSFormat.matches(header, size: size)
    else { throw CatalogFile.damaged }
    var end = 0
    var index = extents.startIndex
    func nextFile() throws -> (folder: Int, row: Int, size: Int)? {
      while index < extents.count {
        let extent = extents[index]
        index += 1
        guard extent.start >= end, extent.start < extent.end, extent.end <= size else {
          throw CatalogFile.damaged
        }
        end = extent.end
        let length = end - extent.start
        switch extent.source {
        case .metadata(let data):
          guard data.count == length else { throw CatalogFile.damaged }
        case .file(let folder, let row):
          guard extent.start % HFSFormat.block == 0 else { throw CatalogFile.damaged }
          return (folder, row, length)
        case .filePage, .indexPage: throw CatalogFile.damaged
        }
      }
      return nil
    }
    for (folder, directory) in directories.enumerated() {
      for (row, item) in directory.items.enumerated() where !item.directory && item.size > 0 {
        guard let next = try nextFile(), next.folder == folder, next.row == row,
          next.size == item.size
        else { throw CatalogFile.damaged }
      }
    }
    guard try nextFile() == nil else { throw CatalogFile.damaged }
  }
  private let extents: [Extent]
  let size: Int
  let container: String?
  private static let limitError = Failure(
    L("Índice local muito grande. Escolha uma subpasta ou use o modo de rede."))
  @concurrent static func build(
    _ storage: Storage, session: UInt64? = nil, journalRoot: URL = Journal.root,
    progress: (@Sendable (Int) async -> Void)? = nil
  ) async throws -> LocalImage {
    guard !storage.profile.canWrite || storage.profile.writableDisk else {
      throw Failure(L("Somente leitura."), 403)
    }
    // One layout describes one remote snapshot. No new directory or
    // approval dialog may silently renew it after a path change.
    let token = session ?? storage.sessionGeneration
    try storage.checkReadSession(token)
    if storage.profile.usesLargeCatalog {
      let catalog = try await LargeCatalog.build(
        storage, session: token, journalRoot: journalRoot, progress: progress)
      var layout = [Directory]()
      var extra = 0
      for folder in catalog.folders {
        if let groups = catalog.groups[folder.path] {
          let items = groups.map(\.entry)
          let bytes = items.reduce(folder.path.isEmpty ? 96 : 0) { $0 + ExFAT.recordSize($1) }
          layout.append(Directory(path: folder.path, items: items, bytes: bytes))
          layout += groups.map { Directory(path: $0.id, items: [], bytes: $0.bytes) }
          extra += groups.count
        } else {
          layout.append(Directory(path: folder.path, items: [], bytes: folder.bytes))
        }
      }
      let image = try LocalImage(
        label: storage.profile.name, folders: layout, total: catalog.bytes,
        entries: catalog.count + extra, editing: false, capacity: .standard, catalog: catalog,
        reserve: storage.catalogReserve)
      try Task.checkCancellation()
      try await storage.useCatalog(catalog)
      try storage.checkReadSession(token)
      return image
    }
    // Apply the same authenticated display hints as the network volume.
    // A writable snapshot must still include every server entry for diffing.
    let kind = storage.profile.kind
    let reservations =
      !storage.profile.writableDisk && (kind.usesRename || kind == .dav)
      ? FinderReservations(profile: storage.profile, root: journalRoot) : nil
    var inspected = 0
    var pending = [""]
    var folders = [Directory]()
    var entries = 0
    var total = 0
    var metadata = 0
    var nextReport = ContinuousClock.now
    while let path = pending.popLast() {
      try Task.checkCancellation()
      let all = try await storage.imageEntries(path, remaining: 200_000 - inspected, session: token)
      inspected += all.count
      let items = reservations?.visible(all, in: path) ?? all
      entries += items.count
      try ExFAT.validate(items, in: path)
      var bytes = path.isEmpty ? 96 : 0
      for item in items {
        bytes += ExFAT.recordSize(item)
        if path.utf8.count + (path.isEmpty ? 0 : 1) + item.name.utf8.count > 4096 {
          throw Compatibility.failure(
            L("Caminho acima de 4.096 bytes."), at: path.appendingRemote(item.name), network: false)
        }
        if item.directory {
          let next = path.appendingRemote(item.name)
          guard folders.count + pending.count < 4095 else {
            throw Compatibility.failure(L("Limite de 4.096 pastas no disco."), at: next)
          }
          pending.append(next)
        } else {
          guard item.size <= (16 << 40) - total else {
            throw Compatibility.failure(
              L("Limite de 16 TiB no disco."), at: path.appendingRemote(item.name))
          }
          total += Int(item.size)
        }
      }
      metadata += bytes
      guard metadata <= 48 << 20 else {
        throw Compatibility.failure(L("Limite de 48 MiB de metadados."), at: path)
      }
      folders.append(Directory(path: path, items: items, bytes: max(32, bytes)))
      if let progress, pending.isEmpty || .now >= nextReport {
        await progress(entries)
        nextReport = .now + .milliseconds(350)
        try Task.checkCancellation()
        try storage.checkReadSession(token)
      }
    }
    let image = try LocalImage(
      label: storage.profile.name, folders: folders, total: total, entries: entries,
      editing: storage.profile.writableDisk, capacity: storage.profile.editCapacity ?? .standard,
      reserve: storage.catalogReserve, memoryOnly: storage.profile.kind == .crypt)
    try Task.checkCancellation()
    try storage.checkReadSession(token)
    return image
  }
  private init(
    label: String, folders: [Directory], total: Int, entries: Int, editing: Bool,
    capacity: EditCapacity, savedContainer: String? = nil, savedHFS: Bool? = nil,
    exFATDates: Bool = false, catalog: LargeCatalog? = nil,
    reserve: Int64 = 0, memoryOnly: Bool = false
  ) throws {
    self.catalog = catalog
    self.memoryOnly = memoryOnly
    self.exFATDates = exFATDates
    // Old exFAT images could place a large root behind an extra folder
    // to bound the sector probes during attach. HFSX has a catalog tree,
    // so the real root is also the Finder drop target for new disks.
    container = savedContainer
    var layout = folders
    if let container {
      let child = Entry(name: container, directory: true)
      layout.insert(
        Directory(path: "/", items: [child], bytes: 96 + ExFAT.recordSize(child)), at: 0)
    }
    directories = layout
    // Concurrent clients of a wide exFAT directory can receive duplicate
    // or missing rows even when the image and the first listing are valid.
    // An empty editing disk can grow just as wide in one Finder paste.
    // Never reinterpret a persisted writable disk or its shadow.
    if savedHFS ?? (editing || folders.contains(where: { $0.bytes > 48 << 10 })) {
      let built = try Self.hfsLayout(
        label: label, directories: layout,
        entries: entries + (container == nil ? 0 : 1), catalog: catalog, reserve: reserve,
        memoryOnly: memoryOnly, capacity: editing ? capacity : nil, exFATDates: exFATDates)
      size = built.size
      extents = built.extents
      spilled = built.pages
      metadataFile = built.file
      isHFS = true
      writableHFS = editing
      return
    }
    let geometry = try ExFAT.Geometry(
      folders: folders, total: total, entries: entries, editing: editing, capacity: capacity)
    let block = geometry.block
    let count = geometry.count
    let fatSectors = geometry.fatSectors
    let heap = geometry.heap
    let heapByte = heap * 512
    func position(_ cluster: Int) -> Int { geometry.position(cluster) }
    func blocks(_ bytes: Int) -> Int { geometry.blocks(bytes) }
    size = geometry.size
    let bitmapBytes = (count + 7) / 8
    let upcase = 2 + blocks(bitmapBytes)
    let root = upcase + blocks(ExFAT.table.count)
    var next = root
    var starts = [String: (Int, Int)]()
    for folder in layout {
      let n = blocks(folder.bytes)
      starts[folder.path] = (next, n * block)
      next += n
    }
    // Leave an unallocated window *after* the last directory too. An
    // aligned read of its tail must not depend on any object's contents.
    let firstFile = next + blocks(4 << 20)
    var dataCluster = firstFile
    var meta = [Extent]()
    var files = [Extent]()
    func add(_ start: Int, _ data: Data) {
      meta.append(Extent(start: start, end: start + data.count, source: .metadata(data)))
    }
    add(
      0,
      ExFAT.boot(
        sectors: size / 512, fatSectors: fatSectors, heap: heap, clusters: count, root: root,
        block: block))
    add(65536, ExFAT.fat(root: root, end: root + blocks(layout[0].bytes), upcase: upcase))
    add(position(upcase), ExFAT.table)
    for (i, folder) in layout.enumerated() {
      var data =
        i == 0
        ? ExFAT.header(label: label, bitmapBytes: bitmapBytes, upcase: upcase) : Data()
      if let catalog, let range = catalog.pageRanges[folder.path] {
        guard let start = starts[folder.path]?.0 else { throw Self.limitError }
        var location = position(start)
        let beginning = location
        for page in range {
          try Task.checkCancellation()
          let pageStart = position(dataCluster)
          for item in try catalog.entries(page) {
            if item.directory {
              guard
                let (child, length) = starts[catalog.pages[page].folder.appendingRemote(item.name)]
              else {
                throw Self.limitError
              }
              ExFAT.append(item, first: child, bytes: length, to: &data)
            } else {
              let n = Int(item.size)
              ExFAT.append(item, first: n == 0 ? 0 : dataCluster, bytes: n, to: &data)
              dataCluster += blocks(n)
            }
          }
          if pageStart < position(dataCluster) {
            files.append(
              Extent(start: pageStart, end: position(dataCluster), source: .filePage(page, block)))
          }
          meta.append(
            Extent(start: location, end: location + data.count, source: .indexPage(spilled.count)))
          spilled.append(try catalog.file.append(data))
          location += data.count
          data.removeAll(keepingCapacity: true)
        }
        // The root's header is reserved at scan time. A large root lives
        // under the container, which owns the actual header in that case.
        if !data.isEmpty {
          add(location, data)
          location += data.count
        }
        let reserved = i != 0 && folder.path.isEmpty ? 96 : 0
        guard max(32, location - beginning + reserved) == folder.bytes else {
          throw Self.limitError
        }
        continue
      }
      data.reserveCapacity(folder.bytes)
      for (j, item) in folder.items.enumerated() {
        if j.isMultiple(of: 512) { try Task.checkCancellation() }
        if item.directory {
          let child =
            catalog?.groups[folder.path]?[j].id
            ?? (folder.path == "/" ? "" : folder.path.appendingRemote(item.name))
          guard let (first, length) = starts[child] else {
            throw Self.limitError
          }
          ExFAT.append(item, first: first, bytes: length, to: &data)
        } else {
          let n = Int(item.size)
          ExFAT.append(item, first: n == 0 ? 0 : dataCluster, bytes: n, to: &data)
          if n > 0 {
            let at = position(dataCluster)
            files.append(Extent(start: at, end: at + n, source: .file(i, j)))
            dataCluster += blocks(n)
          }
        }
      }
      if !data.isEmpty, let start = starts[folder.path]?.0 { add(position(start), data) }
    }
    guard dataCluster <= count + 2 - blocks(2 << 20) else { throw Self.limitError }
    var bitmap = Data(count: bitmapBytes)
    for range in [2..<next, firstFile..<dataCluster] {
      for n in range { bitmap[(n - 2) / 8] |= 1 << ((n - 2) % 8) }
    }
    add(heapByte, bitmap)
    extents = meta.sorted { $0.start < $1.start } + files
  }
  private struct HFSLayout {
    let size: Int
    let extents: [Extent]
    let pages: [CatalogFile.Slice]
    let file: CatalogFile?
  }

  /// Use the same logical paths, cache and per-file proofs as the exFAT
  /// image. Catalog sorting must never change the file-to-block mapping.
  private static func hfsLayout(
    label: String, directories: [Directory], entries: Int, catalog: LargeCatalog?,
    reserve: Int64, memoryOnly: Bool, capacity: EditCapacity?, exFATDates: Bool
  ) throws -> HFSLayout {
    var hfs = try HFSBuilder(
      label: label, directories: directories.count, reserve: reserve, memoryOnly: memoryOnly)
    let block = HFSFormat.block
    var files = [Extent]()
    var offsets = [String: Int]()
    for (i, folder) in directories.enumerated() {
      guard offsets.updateValue(i, forKey: folder.path) == nil else { throw CatalogFile.damaged }
    }
    for (i, folder) in directories.enumerated() {
      try Task.checkCancellation()
      if let catalog, let range = catalog.pageRanges[folder.path] {
        for page in range {
          try Task.checkCancellation()
          let first = hfs.nextBlock
          let parent = catalog.pages[page].folder
          for item in try catalog.entries(page) {
            let child = item.directory ? offsets[parent.appendingRemote(item.name)] : nil
            try hfs.add(item, to: i, child: child)
          }
          if hfs.nextBlock > first {
            files.append(
              Extent(
                start: first * block, end: hfs.nextBlock * block, source: .filePage(page, block)))
          }
        }
      } else {
        for (j, item) in folder.items.enumerated() {
          let start = hfs.nextBlock * block
          let child: Int?
          if item.directory {
            let path =
              catalog?.groups[folder.path]?[j].id
              ?? (folder.path == "/" ? "" : folder.path.appendingRemote(item.name))
            child = offsets[path]
          } else {
            child = nil
          }
          if exFATDates {
            var record = item
            record.modified = Date(timeIntervalSince1970: Double(ExFAT.unixTime(item.modified)))
            try hfs.add(record, to: i, child: child)
          } else {
            try hfs.add(item, to: i, child: child)
          }
          if !item.directory && item.size > 0 {
            files.append(Extent(start: start, end: start + Int(item.size), source: .file(i, j)))
          }
        }
      }
    }
    // A writable base must persist every metadata page, including the
    // volume ID. A crypt mount must never spill decrypted filenames.
    let file =
      try capacity == nil && !memoryOnly && entries > 8192
      ? CatalogFile(keepFree: reserve) : nil
    var pages = [CatalogFile.Slice]()
    var meta = [Extent]()
    let size = try hfs.finish(entries: entries, capacity: capacity) { offset, data in
      let source: Source
      if let file, data.count == HFSTree.bytes {
        source = .indexPage(pages.count)
        pages.append(try file.append(data))
      } else {
        source = .metadata(data)
      }
      meta.append(Extent(start: offset, end: offset + data.count, source: source))
    }
    // The file array is already in increasing physical order. Only
    // metadata (including the backup header) needs to be reordered.
    meta.sort { $0.start < $1.start }
    let split = meta.firstIndex { $0.start >= (files.first?.start ?? size) } ?? meta.endIndex
    let layout = Array(meta[..<split]) + files + meta[split...]
    var end = 0
    for extent in layout {
      guard extent.start >= end, extent.start < extent.end, extent.end <= size else {
        throw CatalogFile.damaged
      }
      end = extent.end
    }
    return HFSLayout(size: size, extents: layout, pages: pages, file: file)
  }

  /// First access to a very large, cold exFAT directory can return an
  /// incomplete list even when all image requests succeeded. Check the
  /// mounted names against the immutable image before reporting readiness.
  @concurrent func confirmLargeDirectories(at point: URL) async throws {
    let limit = LargeCatalog.directLimit
    var info = stat()
    guard lstat(point.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      throw CheckedDirectory.incomplete
    }
    let root = container.map { point.appendingPathComponent($0, isDirectory: true) } ?? point
    if let catalog {
      for folder in catalog.folders where folder.count > limit && catalog.groups[folder.path] == nil
      {
        let path = try catalog.resolve(folder.path).visible
        let target = path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true)
        var page = -1
        var rows = [Entry]()
        try CheckedDirectory.confirm(target, device: info.st_dev, count: folder.count) { i in
          let next = folder.range.lowerBound + i / CatalogCodec.pageSize
          guard folder.range.contains(next) else { throw CatalogFile.damaged }
          if next != page {
            page = next
            rows = try catalog.entries(page)
          }
          let item = i % CatalogCodec.pageSize
          guard rows.indices.contains(item) else { throw CatalogFile.damaged }
          return rows[item].name
        }
      }
    } else {
      for folder in directories where folder.items.count > limit {
        let target =
          folder.path.isEmpty ? root : root.appendingPathComponent(folder.path, isDirectory: true)
        try CheckedDirectory.confirm(
          target, device: info.st_dev, count: folder.items.count, memoryOnly: memoryOnly
        ) { i in
          folder.items[i].name
        }
      }
    }
  }

  // Read-only images already contain the complete tree. Avoid flattening it
  // or listing any remote directory for search, including when offline.
  func searchIndex(_ query: String, skip: Int, filter: SearchFilter = .init()) throws -> SearchPage
  {
    try Task.checkCancellation()
    if let catalog { return try catalog.search(query, skip: skip, filter: filter) }
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty || filter.active else {
      return SearchPage(entries: [], more: false, total: 0)
    }
    let matcher = SearchMatcher(term, filter: filter, paths: true)
    let offset = max(skip, 0)
    var entries = [Entry]()
    var parents = [String]()
    var total = 0
    for directory in directories where directory.path != "/" {
      for (i, item) in directory.items.enumerated() {
        if i.isMultiple(of: 256) { try Task.checkCancellation() }
        guard matcher.matches(item.name, directory: item.directory, in: directory.path) else {
          continue
        }
        if total >= offset && entries.count < 60 {
          entries.append(item)
          parents.append(directory.path)
        }
        total += 1
      }
    }
    return SearchPage(
      entries: entries, more: total - offset > entries.count, total: total,
      parents: parents)
  }
  func list(_ path: String) throws -> [Entry] {
    guard catalog == nil else { throw Self.limitError }
    guard let items = directories.first(where: { $0.path == path })?.items else {
      throw Failure(L("Item não encontrado."), 404)
    }
    return items
  }
  #if DEBUG || MOUNTLY_BENCH
    var usesTemporaryIndex: Bool { metadataFile != nil || !spilled.isEmpty }

    func legacyTestImage(label: String) throws -> LocalImage {
      let folders = directories.filter { $0.path != "/" }
      let entries = folders.flatMap(\.items)
      return try LocalImage(
        label: label, folders: folders,
        total: entries.filter { !$0.directory }.reduce(0) { $0 + Int($1.size) },
        entries: entries.count, editing: true, capacity: .standard, savedContainer: container,
        savedHFS: false)
    }

    static func directoryTestImage(
      _ items: [Entry], child: Bool = false, editing: Bool = false, legacy: Bool = false
    ) throws -> LocalImage {
      let root = Directory(
        path: "", items: items, bytes: items.reduce(96) { $0 + ExFAT.recordSize($1) })
      return try LocalImage(
        label: "Fixture", folders: [root], total: items.reduce(0) { $0 + Int($1.size) },
        entries: items.count, editing: editing, capacity: .standard,
        savedContainer: child || (legacy && root.bytes > 256 << 10) ? L("Arquivos") : nil,
        savedHFS: legacy ? false : nil)
    }

    var singleFileExtent: Range<Int>? {
      let files = extents.filter {
        if case .file = $0.source { return true }
        return false
      }
      guard files.count == 1, let file = files.first else { return nil }
      return file.start..<file.end
    }
  #endif

  private struct Delivery {
    let epoch: UInt64
    struct Segment {
      let path: String
      let offset: Int
      let count: Int
    }
    var reservation: ImageTransfers.Reservation?
    var first: Segment?
    var more = [Segment]()
    mutating func add(_ path: String, at offset: Int, count: Int) {
      let segment = Segment(path: path, offset: offset, count: count)
      if first == nil { first = segment } else { more.append(segment) }
    }
    func record(on activity: ReadActivity) {
      guard let first else { return }
      activity.received(first.path, at: Int64(first.offset), count: first.count, epoch: epoch)
      for part in more {
        activity.received(part.path, at: Int64(part.offset), count: part.count, epoch: epoch)
      }
    }
  }

  private func fragment(
    _ item: Entry, in folder: String, offset: Int, count: Int, direct: Bool,
    storage: Storage, token: UInt64, delivery: inout Delivery
  ) async throws -> Data {
    let path = folder.appendingRemote(item.name)
    let fragment: DiskReads.Fragment
    do {
      fragment = try await reads.fragment(
        storage, path: path, entry: item, offset: offset, count: count, session: token)
    } catch {
      storage.readActivity.failed(
        storage.profile.kind == .crypt ? nil : path, error: error, epoch: delivery.epoch)
      throw error
    }
    // A direct slice stays alive through the send. Mixed ranges
    // copy into a small local buffer and never nest reservations.
    if direct { delivery.reservation = fragment.reservation }
    try storage.checkReadSession(token)
    guard fragment.data.count == count else { throw Failure(L("Leitura incompleta."), 502) }
    delivery.add(path, at: offset, count: count)
    return fragment.data
  }

  /// A page covers the allocated clusters of at most 256 objects. Never
  /// request end-of-cluster padding from the service or deliver another key's bytes.
  private func filePage(
    _ page: Int, block: Int, range: Range<Int>, direct: Bool,
    storage: Storage, token: UInt64, delivery: inout Delivery
  ) async throws -> Data {
    guard let catalog, catalog.pages.indices.contains(page), block > 0 else {
      throw Self.limitError
    }
    let folder = catalog.pages[page].folder
    var start = 0
    var result = Data()
    for item in try catalog.entries(page) where !item.directory && item.size > 0 {
      let length = Int(item.size)
      let next = start + ((length + block - 1) / block) * block
      if start >= range.upperBound { break }
      let first = max(range.lowerBound, start)
      let last = min(range.upperBound, start + length)
      if first < last {
        let single = first == range.lowerBound && last == range.upperBound
        let bytes = try await fragment(
          item, in: folder, offset: first - start, count: last - first,
          direct: direct && single, storage: storage, token: token, delivery: &delivery)
        if single { return bytes }
        if result.isEmpty { result = Data(count: range.count) }
        result.replaceSubrange((first - range.lowerBound)..<(last - range.lowerBound), with: bytes)
      }
      start = next
    }
    guard start >= range.upperBound else { throw CatalogFile.damaged }
    return result.isEmpty ? Data(count: range.count) : result
  }

  private func read(
    _ range: Range<Int>, from storage: Storage, session token: UInt64, delivery: inout Delivery
  ) async throws -> Data {
    guard range.lowerBound >= 0, range.upperBound <= size, range.count <= 4 << 20 else {
      throw Failure(L("Intervalo inválido."), 416)
    }
    try storage.checkReadSession(token)
    var low = 0
    var high = extents.count
    while low < high {
      let mid = low + (high - low) / 2
      if extents[mid].end <= range.lowerBound { low = mid + 1 } else { high = mid }
    }
    var result = Data()
    var cursor = range.lowerBound
    for extent in extents[low...] {
      if extent.start >= range.upperBound { break }
      if extent.start > cursor {
        result.append(Data(count: extent.start - cursor))
        cursor = extent.start
      }
      let end = min(extent.end, range.upperBound)
      let offset = cursor - extent.start
      let part: Data
      switch extent.source {
      case .metadata(let data):
        part = data.subdata(in: offset..<(end - extent.start))
      case .indexPage(let i):
        guard let file = metadataFile ?? catalog?.file, spilled.indices.contains(i) else {
          throw Self.limitError
        }
        let data = try file.read(spilled[i])
        guard data.count == extent.end - extent.start else { throw CatalogFile.damaged }
        part = data.subdata(in: offset..<(end - extent.start))
      case .filePage(let page, let block):
        part = try await filePage(
          page, block: block, range: offset..<(end - extent.start),
          direct: cursor == range.lowerBound && end == range.upperBound,
          storage: storage, token: token, delivery: &delivery)
      case .file(let folder, let index):
        let directory = directories[folder]
        part = try await fragment(
          directory.items[index], in: directory.path,
          offset: offset, count: end - cursor,
          direct: cursor == range.lowerBound && end == range.upperBound,
          storage: storage, token: token, delivery: &delivery)
      }
      guard part.count == end - cursor else { throw Failure(L("Leitura incompleta."), 502) }
      if cursor == range.lowerBound && end == range.upperBound { return part }
      result.append(part)
      cursor = end
    }
    if cursor < range.upperBound { result.append(Data(count: range.upperBound - cursor)) }
    return result
  }
}

extension LocalImage {
  func serve(_ io: HTTP, headers: [String: String], storage: Storage) async throws {
    var fields = [
      "Content-Type": "application/octet-stream", "Accept-Ranges": "bytes",
      "Cache-Control": "private, no-store",
    ]
    if io.method == "HEAD" {
      try await io.respond(200, fields, length: size)
      return
    }
    guard io.method == "GET", let header = headers["range"] else {
      throw Failure(L("Intervalo inválido."), 416)
    }
    let range = try Bridge.range(header, size: Int64(size))
    #if DEBUG || MOUNTLY_BENCH
      storage.readActivity.requested(range)
    #endif
    fields["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound-1)/\(size)"
    let stamp = storage.readStamp
    let token = stamp.generation
    var at = Int(range.lowerBound)
    while at < Int(range.upperBound) {
      let end = min(at + storage.imageReadLimit, Int(range.upperBound))
      var delivery = Delivery(epoch: stamp.epoch)
      let part = try await read(at..<end, from: storage, session: token, delivery: &delivery)
      try storage.checkReadSession(token)
      if !io.sent { try await io.respond(206, fields, length: range.count) }
      try await io.send(
        part, ending: !io.reusable && end == range.upperBound, holding: delivery.reservation)
      withExtendedLifetime(delivery.reservation) {
        delivery.record(on: storage.readActivity)
      }
      at = end
    }
  }
}
