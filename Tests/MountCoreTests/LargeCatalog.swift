import Foundation
import Testing

@testable import MountCore

@Test func catalogCodecAndIntegrity() throws {
  let row = Entry(
    name: "Cafe\u{301} ã-🧩.mov", size: 17 << 30,
    modified: Date(timeIntervalSinceReferenceDate: 98.125), etag: "\"v1\"")
  let items = [row, Entry(name: "Pasta", directory: true), Entry(name: "Vazio", etag: "\"0\"")]
  let packed = try CatalogCodec.pack(items)
  let unpacked = try CatalogCodec.unpack(packed, count: items.count)
  #expect(unpacked == items)
  #expect(unpacked[0].name.utf8.elementsEqual(row.name.utf8))
  for n in 0..<packed.count {
    #expect(throws: Failure.self) {
      try CatalogCodec.unpack(Data(packed.prefix(n)), count: items.count)
    }
  }
  #expect(throws: Failure.self) { try CatalogCodec.unpack(packed, count: items.count - 1) }
  let file = try CatalogFile(keepFree: 0, limit: packed.count)
  let slice = try file.append(packed)
  #expect(try file.read(slice) == packed)
  #expect(throws: Failure.self) { try file.append(packed) }
  #expect(try file.read(slice) == packed)
  #if DEBUG
    try file.damageForTesting(slice)
    #expect(throws: Failure.self) { try file.read(slice) }
  #endif
}
@Test func catalogNamesAcrossPages() throws {
  for (first, last) in [("foto.JPG", "Foto.jpg"), ("1", "1"), ("cafe\u{301}", "café")] {
    let names = try CatalogNames()
    try names.check(first, folder: "test")
    for i in 0..<2000 { try names.check("other-\(i)", folder: "test") }
    #expect(throws: Failure.self) { try names.check(last, folder: "test") }
  }
}

@Test func s3CatalogTimestampsAndRows() throws {
  func decode(_ row: String) throws -> [Entry] {
    let xml = "<ListBucketResult><IsTruncated>false</IsTruncated>" + row + "</ListBucketResult>"
    return try Listing.s3(Data(xml.utf8), prefix: "").0
  }
  let old = ISO8601DateFormatter()
  let oldFractions = ISO8601DateFormatter()
  oldFractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  let times = [
    "2026-01-11T14:10:00.000Z", "2026-01-11T14:10:00Z", "2026-01-11T14:10:00.123Z",
    "2026-01-11T14:10:00.456Z", "2026-01-11T14:10:00.123456Z", "2025-12-31T23:59:60Z",
    "2026-01-11T14:10:00.000+01:00", "2000-12-31T23:59:59.000Z", "2024-02-29T14:10:00.000Z",
    "1970-01-01T00:00:00Z", "invalid", "",
  ]
  var rows = ""
  for (i, time) in times.enumerated() {
    rows += "<Contents><Key>\(i)</Key><LastModified>\(time)</LastModified><Size>0</Size></Contents>"
  }
  let entries = try decode(rows)
  #expect(entries.count == times.count)
  for (entry, time) in zip(entries, times) {
    let expected = oldFractions.date(from: time) ?? old.date(from: time) ?? .distantPast
    #expect(
      entry.modified.timeIntervalSinceReferenceDate.bitPattern
        == expected.timeIntervalSinceReferenceDate.bitPattern)
  }
  for extra in [
    "<Key>b</Key>", "<Size>12</Size>", "<ETag>x</ETag><ETag>y</ETag>",
    "<LastModified/><LastModified/>", "<Prefix>folder/</Prefix>",
  ] {
    #expect(throws: Failure.self) {
      try decode("<Contents><Key>a</Key><Size>1</Size>" + extra + "</Contents>")
    }
  }
  #expect(throws: Failure.self) { try decode("<KeyCount>1</KeyCount>") }
  #expect(throws: Failure.self) {
    try decode("<CommonPrefixes><Prefix>folder</Prefix></CommonPrefixes>")
  }
}

@Test func catalogModeBackup() throws {
  var p = Profile()
  p.kind = .s3
  p.bucket = "test"
  p.name = "Library"
  p.port = 443
  p.localDisk = true
  p.largeCatalog = true
  p.groupLargeFolders = false
  let item = SettingsArchive.Connection(p, favorites: [], includeNetworks: false)
  let archive = try SettingsArchive(connections: [item], performance: SettingsArchive.defaults)
  let loaded = try SettingsArchive.read(archive.encoded())
  let restored = try #require(loaded.connections.first).draft()
  #expect(restored.profile.usesLargeCatalog && restored.profile.groupLargeFolders == false)
  p.readOnly = false
  #expect(!p.usesLargeCatalog)
  p.readOnly = true
  p.localDisk = false
  #expect(!p.usesLargeCatalog)
  p.localDisk = true
  for kind in Provider.allCases {
    p.kind = kind
    #expect(p.usesLargeCatalog == [.s3, .sftp, .ftp, .ftps, .implicitFTPS, .dav].contains(kind))
    if p.usesLargeCatalog {
      let current = SettingsArchive.Connection(p, favorites: [], includeNetworks: false)
      let draft = try current.draft().profile
      #expect(draft.usesLargeCatalog && draft.groupLargeFolders == false && draft.kind == kind)
    }
    p.readOnly = false
    #expect(!p.usesLargeCatalog)
    p.readOnly = true
  }
}

private func mixedCatalog(_ storage: Storage, scratch: URL) async throws {
  let bridge = try await Bridge.local(storage)
  defer { bridge.stop() }
  let point = try await Mount.attach(bridge)
  do {
    let leaf = "Café/folha & 1.bin"
    let real = try await bridge.finderPath(leaf)
    let decomposed = real.decomposedStringWithCanonicalMapping
    let translated = try await bridge.remotePath(decomposed)
    #expect(translated.utf8.elementsEqual(leaf.utf8))
    #expect(bridge.indicatorPath(real) == leaf)
    let empty = try await bridge.favoritePath("Café/Vazia")
    let directory = try await FavoriteFolders.resolve(empty, under: point)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    #expect(try Data(contentsOf: point.appending(path: real)) == Data("test".utf8))
    let network = await storage.statistics()
    let search = try await bridge.searchIndex(
      "Cafe/folha", filter: .init(.files, fileExtension: "BIN"))
    let folders = try await bridge.searchIndex("", filter: .init(.folders))
    #expect(Set(folders.rows(in: "").map(\.id)) == Set(["Café", "Café/Vazia"]))
    let current = await storage.statistics()
    #expect(current.requests == network.requests && current.bytes == network.bytes)
    #expect(search.total == 1 && search.rows(in: "").first?.id == leaf)
    let snapshot = try await FolderSnapshot.capture(
      storage, source: "", destination: scratch.appending(path: "target"),
      control: DownloadControl(), selection: ["Café": true, "k-0000001.bin": false])
    #expect(Set(snapshot.files.map(\.relative)) == [leaf, "k-0000001.bin"])
    #expect(Set(snapshot.directories) == ["", "Café", "Café/Vazia"])
    #expect(snapshot.bytes == 131261)
    print(
      "PASS mixed catalog, virtual paths, canonical Unicode, empty directory, favorites, search and selected manifest"
    )
  } catch { Issue.record(error) }
  try await Mount.ejectImage(point, owner: bridge)
  rmdir(point.path)
}

private func emptyCatalog(_ storage: Storage) async throws {
  let bridge = try await Bridge.local(storage)
  defer { bridge.stop() }
  let catalog = try #require(bridge.image?.catalog)
  #expect(catalog.count == 0 && catalog.pages.isEmpty && catalog.folders.count == 1)
  let page = try await bridge.search("", query: "", skip: 0)
  #expect(page.entries.isEmpty && !page.more && page.total == 0)
  let point = try await Mount.attach(bridge)
  do {
    #expect(try FileManager.default.contentsOfDirectory(atPath: point.path).isEmpty)
  } catch { Issue.record(error) }
  try await Mount.ejectImage(point, owner: bridge)
  rmdir(point.path)
  print("PASS empty catalog")
}

// Read the start cluster from the raw filesystem records served to DiskImages. Use
// neither the production offset table nor the image reader to derive the answer.
private func catalogBoundaries(_ storage: Storage, hfs: Bool) async throws {
  let bridge = try await Bridge.local(storage)
  defer { bridge.stop() }
  let url = try await bridge.start().appendingPathComponent("Mountly.dmg")
  let session = URLSession(configuration: .ephemeral)
  defer { session.invalidateAndCancel() }
  func part(_ start: Int, _ count: Int) async throws -> Data {
    var request = URLRequest(url: url)
    request.setValue("bytes=\(start)-\(start + count - 1)", forHTTPHeaderField: "Range")
    let (data, response) = try await session.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 206, data.count == count else {
      throw Failure("Invalid image response")
    }
    return data
  }
  func number(_ data: Data, _ at: Int) -> Int {
    Int(
      UInt32(
        littleEndian: data.withUnsafeBytes {
          $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)
        }))
  }
  let block = 32 << 10
  var records = [(offset: Int, bytes: Int)]()
  if hfs {
    func numberBE(_ data: Data, _ at: Int, _ width: Int = 4) throws -> Int {
      guard at >= 0, at <= data.count - width else { throw Failure("Bad HFSX field") }
      var n = 0
      for byte in data[at..<(at + width)] {
        guard n <= (Int.max >> 8) else { throw Failure("Bad HFSX number") }
        n = n << 8 | Int(byte)
      }
      return n
    }
    let header = try await part(1024, 512)
    try #require(try numberBE(header, 0) == 0x4858_0005)
    try #require(try numberBE(header, 40) == block)
    let catalog = try numberBE(header, 288) * block
    let tree = try await part(catalog, block)
    let length = try numberBE(tree, 32, 2)
    try #require(length == block)
    var node = try numberBE(tree, 24)
    var visited = Set<Int>()
    while node != 0 {
      try #require(visited.insert(node).inserted && visited.count < 128)
      let leaf = try await part(catalog + node * length, length)
      try #require(leaf[8] == 0xff && leaf[9] == 1)
      let rows = try numberBE(leaf, 10, 2)
      for i in 0..<rows {
        let offset = try numberBE(leaf, length - 2 * (i + 1), 2)
        let body = try offset + 2 + numberBE(leaf, offset, 2)
        guard try numberBE(leaf, body, 2) == 2 else { continue }
        let name = String(format: "k-%07d.bin", records.count)
        try #require(try numberBE(leaf, offset + 2) == 2)
        try #require(try numberBE(leaf, offset + 6, 2) == name.utf16.count)
        for (j, unit) in name.utf16.enumerated() {
          try #require(try numberBE(leaf, offset + 8 + j * 2, 2) == Int(unit))
        }
        let n = try numberBE(leaf, body + 88, 8)
        try #require(try numberBE(leaf, body + 100) == (n + block - 1) / block)
        try records.append((numberBE(leaf, body + 104) * block, n))
      }
      node = try numberBE(leaf, 0)
    }
    try #require(records.count == 1024)
  } else {
    let boot = try await part(0, 512)
    try #require(Int(boot[108]) + Int(boot[109]) == 15)
    let heap = number(boot, 88) << Int(boot[108])
    guard heap > 0 else { throw Failure("Invalid cluster geometry") }
    func position(_ cluster: Int) -> Int { cluster == 0 ? 0 : heap + (cluster - 2) * block }
    let base = position(number(boot, 96))
    let directory = try await part(base, 96 + 262 * 96)
    for i in 0..<262 {
      let record = 96 + i * 96
      try #require(directory[record] == 0x85 && directory[record + 32] == 0xc0)
      records.append((position(number(directory, record + 52)), number(directory, record + 56)))
    }
  }
  for bounds in [0...4, 254...261] {
    var bytes = Data()
    let start = records[bounds.lowerBound].offset
    for i in bounds {
      let n = i % 257 == 1 ? 131257 : i % 257 == 2 ? 0 : i % 500 + 1
      guard records[i].bytes == n, records[i].offset == (n > 0 ? start + bytes.count : 0) else {
        throw Failure("Invalid stream entry \(i)")
      }
      bytes.append(Data(repeating: UInt8(i % 251), count: n))
      bytes.append(Data(count: (block - n % block) % block))
    }
    let full = try await part(start, bytes.count)
    #expect(full == bytes)
    let clipped = try await part(start + 3, bytes.count - 3 - block + 1)
    #expect(clipped == bytes[3..<(bytes.count - block + 1)])
    let padding = try await part(start + block - 512, 512)
    #expect(padding == Data(count: 512))
    let overlap = try await part(start + block - 64, 128)
    #expect(overlap == bytes[(block - 64)..<(block + 64)])
  }
  print("PASS mixed image ranges, zero padding and page boundaries")
}

struct CatalogIdle {
  let cpu: Int64
  let memory: UInt64
  let wakeups: UInt64
  init() throws {
    var info = rusage_info_v4()
    var usage = rusage()
    let rc = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
      }
    }
    guard rc == 0, getrusage(RUSAGE_SELF, &usage) == 0 else {
      throw Failure("Missing resource counters")
    }
    cpu =
      Int64(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
      + Int64(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
    memory = info.ri_phys_footprint
    wakeups = info.ri_pkg_idle_wkups
  }
}

func verifyItems(in directories: [URL], count: Int, listing: Bool = false) throws {
  let prefix = Array((listing ? "file-" : "k-").utf8)
  let suffix = Array((listing ? ".txt" : ".bin").utf8)
  let end = prefix.count + (listing ? 6 : 7)
  var found = [UInt8](repeating: 0, count: (count + 7) / 8)
  var total = 0
  for directory in directories {
    guard let stream = opendir(directory.path) else { throw POSIXError(.EIO) }
    defer { closedir(stream) }
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        break
      }
      let length = Int(entry.pointee.d_namlen)
      let value = try withUnsafeBytes(of: &entry.pointee.d_name) { bytes -> Int in
        if length <= 2 && bytes[0] == 46 { return -1 }
        guard length == end + 4, bytes.prefix(prefix.count).elementsEqual(prefix),
          bytes[end..<length].elementsEqual(suffix)
        else { throw Failure("Unexpected file name in catalog") }
        var n = 0
        for byte in bytes[prefix.count..<end] {
          guard (48...57).contains(byte) else { throw Failure("Malformed number in catalog") }
          n = n * 10 + Int(byte - 48)
        }
        return n
      }
      if value == -1 { continue }
      let mask = UInt8(1 << (value % 8))
      guard value < count, found[value / 8] & mask == 0 else {
        throw Failure("Duplicate or unexpected entry")
      }
      found[value / 8] |= mask
      total += 1
    }
  }
  guard total == count else { throw Failure("Expected \(count) names, saw \(total)") }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PACKED_PORT"] != nil))
func mountedLargeCatalog() async throws {
  let env = ProcessInfo.processInfo.environment
  let count = try #require(env["MOUNTLY_PACKED_COUNT"].flatMap(Int.init))
  let mode = env["MOUNTLY_PACKED_MODE"] ?? "normal"
  var p = Profile()
  p.kind = .s3
  p.name = "Index-" + String(p.id.uuidString.prefix(6))
  p.host = "127.0.0.1"
  p.user = "test"
  p.port = try #require(env["MOUNTLY_PACKED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  p.bucket = "packed-catalog"
  p.localDisk = true
  p.hideLocalDisk = true
  if mode == "edit-search" {
    try await mountedEditSearch(p, count: count)
    return
  }
  p.largeCatalog = true
  p.groupLargeFolders = env["MOUNTLY_PACKED_FLAT"] == "1" ? false : nil
  func peak() -> Int {
    var usage = rusage()
    return getrusage(RUSAGE_SELF, &usage) == 0 ? Int(usage.ru_maxrss) : -1
  }
  let fm = FileManager.default
  let scratch = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: scratch) }
  let cache = BlockCache(root: scratch.appending(path: "cache"))
  if env["MOUNTLY_PACKED_SSD"] == "1" { cache.configure(bytes: 8 << 20) }
  let storage = try Storage(Account(p, secret: "fixture-only"), cache: cache)
  let conflict = ["changed", "wrong-etag", "wrong-size"].contains(mode)
  if mode == "empty" {
    try await emptyCatalog(storage)
    return
  }
  if mode == "boundaries" || mode == "boundaries-exfat" {
    try await catalogBoundaries(storage, hfs: mode == "boundaries")
    return
  }
  if mode == "tree" {
    try await mixedCatalog(storage, scratch: scratch)
    return
  }
  let baseline = peak()
  let start = ContinuousClock.now
  if mode != "normal" && !conflict {
    let job = Task {
      if mode == "limit" {
        _ = try await LargeCatalog.build(storage, limit: count - 1)
      } else {
        _ = try await Bridge.local(storage)
      }
    }
    if mode == "cancel" || mode == "session" {
      for _ in 0..<200 where storage.transportHealth.requests == 0 {
        try await Task.sleep(for: .milliseconds(10))
      }
      if mode == "cancel" { job.cancel() } else { storage.resetSession() }
    }
    do {
      try await job.value
      Issue.record("Mounted incomplete catalog")
    } catch {
      let stats = await storage.statistics()
      #expect(stats.entries == 0 && stats.bytes == 0)
      print(
        "PASS catalog refusal \(mode) requests=\(stats.requests) error=\(error.localizedDescription)"
      )
    }
    return
  }
  let bridge = try await Bridge.local(storage)
  defer { bridge.stop() }
  let indexed = ContinuousClock.now
  let stats = await storage.statistics()
  let catalog = try #require(bridge.image?.catalog)
  #expect(catalog.count == count && stats.entries == 0 && stats.bytes == 0)
  let file = catalog.file
  let last = String(format: "k-%07d.bin", count - 1)
  let space = try file.byteCount
  print(
    "INDEX count=\(count) requests=\(stats.requests) pages=\(catalog.pages.count) time=\(start.duration(to:indexed)) base=\(baseline) peak=\(peak()) scratch=\(space)"
  )
  let typed = SearchFilter(.files, fileExtension: "BIN")
  let filteredAt = ContinuousClock.now
  let typedLast = try await bridge.searchIndex("", skip: count - 1, filter: typed)
  let filteredTime = filteredAt.duration(to: .now)
  #expect(typedLast.total == count && typedLast.entries.map(\.name) == [last] && !typedLast.more)
  let inFolder = try await bridge.search("", query: "", skip: count - 1, filter: typed)
  #expect(inFolder.entries == typedLast.entries && !inFolder.more)
  let current = await storage.statistics()
  #expect(current.requests == stats.requests && current.bytes == stats.bytes)
  print(
    "FILTERED_INDEX count", count, "time", filteredTime, "requests",
    current.requests - stats.requests, "bytes", current.bytes - stats.bytes)
  let result = try await bridge.searchIndex(last)
  #expect(result.total == 1 && result.entries.first?.name == last)
  let tail = try await bridge.search("", query: "", skip: count - 1)
  #expect(tail.entries.count == 1 && !tail.more && tail.total == count)
  let visible = try await bridge.finderPath(last)
  #expect(try await bridge.remotePath(visible) == last)
  #expect(bridge.indicatorPath(visible) == last)
  if count > LargeCatalog.directLimit && p.groupLargeFolders != false {
    let groups = try #require(catalog.groups[""])
    let wrong = groups[0].entry.name + "/" + last
    await #expect(throws: Failure.self) { try await bridge.remotePath(wrong) }
    await #expect(throws: Failure.self) { try await bridge.remotePath(groups[0].entry.name) }
    #expect(bridge.indicatorPath(groups[0].entry.name) == nil)
  }
  let searched = ContinuousClock.now
  print("SEARCH time=\(indexed.duration(to:searched)) peak=\(peak())")
  if env["MOUNTLY_PACKED_MOUNT"] == "1" {
    let point = try await Mount.attach(bridge)
    do {
      let mounted = ContinuousClock.now
      let directory = point.appending(path: visible).deletingLastPathComponent()
      var directories = [directory]
      if let groups = catalog.groups[""] {
        let root = directory.deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(Set(names) == Set(groups.map { $0.entry.name }))
        directories = groups.map { root.appending(path: $0.entry.name) }
      }
      try verifyItems(in: directories, count: count)
      let listed = ContinuousClock.now
      let after = await storage.statistics()
      #expect(after.requests == stats.requests && after.bytes == 0)
      let fm = FileManager.default
      let destination = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      for n in [0, 1, 2, 255, 256, 257, 999, 1000, count / 2, count - 1] {
        let name = String(format: "k-%07d.bin", n)
        let route = try await bridge.finderPath(name)
        #expect(try await bridge.remotePath(route) == name)
        let url = point.appending(path: route)
        let length = n % 257 == 1 ? 131257 : n % 257 == 2 ? 0 : n % 500 + 1
        let expected = Data(repeating: UInt8(n % 251), count: length)
        let bytes = try Data(contentsOf: url)
        guard bytes == expected else {
          throw Failure("Incorrect bytes in \(name), got \(bytes.count)")
        }
        if n == 1 {
          try fm.copyItem(at: url, to: destination)
          defer { try? fm.removeItem(at: destination) }
          #expect(try Data(contentsOf: destination) == expected)
        }
      }
      let end = await storage.statistics()
      let sessions = try #require(bridge.imageConnections?.statistics)
      #expect(sessions.failed == 0 && sessions.lastStatus == nil)
      print(
        "MOUNT attach=\(searched.duration(to:mounted)) list=\(mounted.duration(to:listed)) read=\(listed.duration(to:.now)) peak=\(peak()) content=\(end.bytes) sessions=\(sessions.accepted) requests=\(sessions.requests)"
      )
      if let seconds = env["MOUNTLY_PACKED_IDLE"].flatMap(Int.init), seconds > 0 {
        try await Task.sleep(for: .seconds(2))
        let before = await storage.statistics()
        let start = try CatalogIdle()
        try await Task.sleep(for: .seconds(seconds))
        let idle = try CatalogIdle()
        let after = await storage.statistics()
        #expect(before.requests == after.requests && before.bytes == after.bytes)
        print(
          "IDLE seconds=\(seconds) requests=\(after.requests-before.requests) cpu_us=\(idle.cpu-start.cpu) memory=\(start.memory)...\(idle.memory) wakeups=\(idle.wakeups-start.wakeups)"
        )
      }
    } catch { Issue.record(error) }
    try await Mount.ejectImage(point, owner: bridge)
    rmdir(point.path)
  }
  let output = scratch.appending(path: "verified.bin")
  do {
    try await storage.download("k-0000001.bin", to: output, control: DownloadControl()) { _, _ in }
    guard !conflict else { throw Failure("Accepted object change") }
    #expect(try Data(contentsOf: output) == Data(repeating: 1, count: 131257))
  } catch let error as Failure where conflict && error.status == 412 {
    #expect(!fm.fileExists(atPath: output.path))
    print("PASS protected verified copy \(mode)")
    return
  }
  #if DEBUG
    try catalog.file.damageForTesting(catalog.pages[0].slice)
    #expect(throws: Failure.self) { try catalog.resolve("k-0000001.bin") }
  #endif
  print("PASS large catalog \(count)")
}
