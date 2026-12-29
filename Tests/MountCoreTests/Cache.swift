import Foundation
import Testing

@testable import MountCore

@Test func cacheBudgetAndIntegrity() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let cache = BlockCache(root: root)
  var p = Profile()
  p.kind = .s3
  func key(_ tag: String) -> String? {
    BlockCache.key(
      profile: p, path: "file", entry: Entry(name: "file", etag: tag), at: 0, count: 4096)
  }
  #expect(key("W/\"version\"") == nil)
  let a = try #require(key("\"a\""))
  let b = try #require(key("\"b\""))
  let c = try #require(key("\"c\""))
  p.id = UUID()
  #expect(key("\"a\"") != a)
  let block = Data(repeating: 1, count: 4096)
  cache.put(block, for: a)
  #expect(cache.byteCount == 0)
  cache.configure(bytes: 2 * 4128)
  cache.put(block, for: a)
  cache.put(block, for: b)
  #expect(cache.get(a, count: 4096) == block)
  cache.put(block, for: c)
  #expect(cache.byteCount == 8256)
  #expect(cache.get(b, count: 4096) == nil)
  try Data(repeating: 0, count: 4128).write(to: root.appendingPathComponent(a))
  #expect(cache.get(a, count: 4096) == nil)
  let restored = BlockCache(root: root)
  restored.configure(bytes: 8256)
  #expect(restored.get(c, count: 4096) == block)
  restored.purge()
  #expect(restored.byteCount == 0)
}

@Test func longNames() throws {
  let listing =
    "-rw-r--r--  1 bob users  44 Feb 23  2023   hello world.txt\r\n-rw-r--r--     bob users  45 Jan  1 12:00 two\n"
  let files = try Listing.unix(Data(listing.utf8))
  #expect(files.map(\.name) == ["  hello world.txt", "two"])
  #expect(files.map(\.size) == [44, 45])
  #expect(throws: Failure.self) { try Listing.unix(Data("incomplete".utf8)) }
}

@Test func portableTemplates() throws {
  var p = Profile()
  p.name = "Example"
  p.host = "example.org"
  p.user = "sensitive"
  p.key = "/keys/sensitive"
  p.known = "/keys/sensitive"
  p.auto = true
  p.readOnly = false
  p.allowPlain = true
  let data = try ConnectionTemplate(p).encoded()
  #expect(!String(decoding: data, as: UTF8.self).contains("sensitive"))
  var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  json["auto"] = true
  json["user"] = "sensitive"
  json["allowPlain"] = true
  let imported = try ConnectionTemplate.read(JSONSerialization.data(withJSONObject: json))
  #expect(imported.profile.id != p.id)
  #expect(imported.profile.host == p.host)
  #expect(
    imported.profile.user.isEmpty && imported.profile.key.isEmpty && imported.profile.known.isEmpty)
  #expect(!imported.profile.auto && imported.profile.readOnly && !imported.profile.allowPlain)
  #expect(throws: Failure.self) { try ConnectionTemplate.read(Data(count: 65537)) }
}

@Test func conditionalMounts() throws {
  var p = Profile()
  p.name = "Test"
  p.kind = .smb
  p.host = "server"
  p.root = "share"
  p.wifi = "Office"
  #expect(!p.matchesWiFi("Office"))
  p.auto = true
  #expect(p.matchesWiFi("Office"))
  #expect(!p.matchesWiFi(nil))
  #expect(!p.matchesWiFi("office"))
  #expect(try ConnectionTemplate.read(ConnectionTemplate(p).encoded()).profile.wifi == nil)
  p.wifi = String(repeating: "a", count: 33)
  #expect(throws: Failure.self) { try p.validate() }
}

@Test func swappedCacheBlocksFailClosed() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let cache = BlockCache(root: root)
  cache.configure(bytes: 1 << 20)
  var p = Profile()
  p.kind = .s3
  let entry = Entry(name: "item", size: 8192, etag: "\"v1\"")
  func key(_ offset: Int64) throws -> String {
    try #require(BlockCache.key(profile: p, path: "item", entry: entry, at: offset, count: 4096))
  }
  let first = try key(0)
  let second = try key(4096)
  cache.put(Data(repeating: 1, count: 4096), for: first)
  cache.put(Data(repeating: 2, count: 4096), for: second)
  try Data(contentsOf: root.appendingPathComponent(second))
    .write(to: root.appendingPathComponent(first))
  let wrong = cache.get(first, count: 4096)
  #expect(wrong == nil)
  #expect(cache.get(second, count: 4096)?.first == 2)
}

@Test func cacheReserveExpiryAndDirectorySafety() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let cache = BlockCache(root: root)
  let bytes = Data(repeating: 7, count: 4096)
  let key = String(repeating: "a", count: 64)
  let file = root.appendingPathComponent(key)
  cache.configure(bytes: 1 << 20, reserveBytes: Int64.max)
  cache.put(bytes, for: key)
  #expect(!fm.fileExists(atPath: file.path))
  cache.configure(bytes: 1 << 20, lifetime: 3600)
  cache.put(bytes, for: key)
  #expect(cache.get(key, count: 4096) == bytes)
  try fm.setAttributes(
    [.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: file.path)
  #expect(cache.get(key, count: 4096) == nil)
  #expect(cache.byteCount == 0)
  cache.put(bytes, for: key)
  try fm.removeItem(at: file)
  try fm.createDirectory(at: file, withIntermediateDirectories: false)
  let userFile = file.appendingPathComponent("unrelated")
  try bytes.write(to: userFile)
  cache.purge()
  #expect(try Data(contentsOf: userFile) == bytes)
}

@Test func adaptiveReadMemory() throws {
  let memory = ReadMemory(bytes: 8 << 20)
  let ids = (0..<32).map { _ in UUID() }
  let block = 1 << 20
  let entry = Entry(name: "a", size: Int64(block), etag: "\"v1\"")
  let path = "café/a"
  func get(_ i: Int, key: String = "café/a", item: Entry? = nil) -> Data? {
    memory.get(ids[i], path: key, entry: item ?? entry, at: 19, count: 24)
  }
  func put(_ i: Int) {
    memory.put(
      ids[i], path: path, entry: entry, at: 0, bytes: Data(repeating: UInt8(i), count: block))
  }
  for i in ids.indices { put(i) }
  #expect(memory.snapshot.bytes == 8 * block)
  #expect(memory.snapshot.peak == 8 * block)
  #expect(get(23) == nil)
  #expect(get(24) == Data(repeating: 24, count: 24))
  #expect(get(24, key: path.decomposedStringWithCanonicalMapping) == nil)
  var changed = entry
  changed.etag = "\"v2\""
  #expect(get(24, item: changed) == nil)
  changed = entry
  changed.size += 1
  #expect(get(24, item: changed) == nil)
  memory.adjust(.warning)
  #expect(memory.snapshot.bytes == 2 * block)
  #expect(get(30) == nil)
  #expect(get(31) != nil && get(24) != nil)
  memory.adjust(.critical)
  put(0)
  #expect(memory.snapshot.bytes == 0)
  #expect(get(0) == nil)
  memory.adjust(.normal)
  #expect(memory.snapshot.limit == 8 * block)
  put(1)
  put(1)
  #expect(memory.snapshot.bytes == block)
  memory.remove(ids[1])
  #expect(memory.snapshot.bytes == 0)
}

@Test func concurrentMemoryPressure() async {
  let memory = ReadMemory(bytes: 512 << 10)
  let entry = Entry(name: "file", size: 65536, etag: "\"tag\"")
  await withTaskGroup(of: Void.self) { group in
    for client in 0..<32 {
      group.addTask {
        let owner = UUID()
        defer { memory.remove(owner) }
        let content = Data(repeating: UInt8(client), count: 65536)
        for i in 0..<64 {
          if client == 0 { memory.adjust([.warning, .critical, .normal][i % 3]) }
          memory.put(owner, path: entry.name, entry: entry, at: 0, bytes: content)
          if let data = memory.get(owner, path: entry.name, entry: entry, at: 1, count: 31) {
            #expect(data == content.prefix(31))
          }
          let stats = memory.snapshot
          #expect(stats.bytes >= 0 && stats.bytes <= stats.limit)
        }
      }
    }
  }
  #expect(memory.snapshot.bytes == 0 && memory.snapshot.peak <= 512 << 10)
}

@Test func automaticMountReasonsFollowEveryNetworkRule() {
  let name = "Café"
  var p = Profile()
  for auto in [false, true] {
    p.auto = auto
    for required in [nil, name] {
      p.wifi = required
      for rule in [nil] + MountNetwork.allCases.map(Optional.some) {
        p.networkRule = rule
        let unconditional = required == nil && rule == nil
        #expect(
          p.automaticMountDecision(nil)
            == (!auto ? .manual : unconditional ? .allowed : .unavailable))
        for mask in 0..<16 {
          let wlan = mask & 1 != 0, wired = mask & 2 != 0
          let standard = mask & 4 != 0, connected = mask & 8 != 0
          for ssid in [nil, "", "Cafe\u{301}", "Other", name] {
            let path = NetworkConditions(
              wireless: wlan, ethernet: wired, standard: standard, ssid: ssid, vpn: connected)
            let interface = wlan != wired
            let named = required == nil || (wlan && ssid?.utf8.elementsEqual(name.utf8) == true)
            let matches =
              (rule != .wireless || wlan) && (rule != .ethernet || wired)
              && (rule != .standard || standard) && (rule != .vpn || connected)
            let expected = auto && (unconditional || (interface && named && matches))
            #expect(p.allowsAutomaticMount(path) == expected)
            #expect((p.automaticMountDecision(path) == .allowed) == expected)
          }
        }
      }
    }
  }
}

@Test func automaticNetworkRules() throws {
  var p = Profile()
  let wifi = NetworkConditions(wireless: true, ethernet: false, standard: true, ssid: "Café")
  let hidden = NetworkConditions(wireless: true, ethernet: false, standard: true, ssid: nil)
  let metered = NetworkConditions(wireless: true, ethernet: false, standard: false, ssid: "Café")
  let cable = NetworkConditions(wireless: false, ethernet: true, standard: true, ssid: nil)
  let ambiguous = NetworkConditions(wireless: true, ethernet: true, standard: true, ssid: "Café")
  #expect(!p.allowsAutomaticMount(wifi))
  p.auto = true
  #expect(p.allowsAutomaticMount(nil))
  p.networkRule = .wireless
  #expect(p.allowsAutomaticMount(hidden) && !p.allowsAutomaticMount(cable))
  #expect(!p.allowsAutomaticMount(ambiguous) && !p.allowsAutomaticMount(nil))
  #expect(p.automaticMountDecision(ambiguous) == .ambiguous)
  #expect(p.automaticMountDecision(cable) == .wireless)
  p.networkRule = .ethernet
  #expect(p.allowsAutomaticMount(cable) && !p.allowsAutomaticMount(wifi))
  #expect(p.automaticMountDecision(wifi) == .ethernet)
  p.networkRule = .vpn
  let vpn = NetworkConditions(
    wireless: true, ethernet: false, standard: true, ssid: "Café", vpn: true)
  #expect(!p.allowsAutomaticMount(nil) && !p.allowsAutomaticMount(wifi))
  #expect(p.automaticMountDecision(wifi) == .vpn)
  #expect(p.allowsAutomaticMount(vpn))
  p.wifi = "Other"
  #expect(!p.allowsAutomaticMount(vpn))
  p.wifi = "Café"
  #expect(p.allowsAutomaticMount(vpn))
  p.wifi = nil
  p.networkRule = .standard
  #expect(!p.allowsAutomaticMount(metered))
  #expect(p.automaticMountDecision(metered) == .standard)
  #expect(p.allowsAutomaticMount(wifi) && p.allowsAutomaticMount(cable))
  p.wifi = "Café"
  #expect(!p.allowsAutomaticMount(cable) && !p.allowsAutomaticMount(hidden))
  #expect(p.allowsAutomaticMount(wifi) && !p.allowsAutomaticMount(metered))
  p.wifi = "Cafe\u{301}"
  #expect(!p.allowsAutomaticMount(wifi))
  #expect(p.automaticMountDecision(hidden) == .missingName)
  #expect(p.automaticMountDecision(wifi) == .otherNetwork)
  let restored = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
  #expect(restored.networkRule == .standard && restored.conditionalMount)
}

@Test func rangeCacheBoundaries() throws {
  let original = Data((0..<(128 << 10)).map { UInt8(truncatingIfNeeded: ($0 / 997) ^ $0) })
  var ranges = RecentRanges()
  let name = "café"
  let entry = Entry(name: name, size: Int64(original.count), etag: "\"strong\"")
  ranges.select(name, entry: entry)
  var blocks = [Range<Int64>: Data]()
  var calls = [Range<Int64>]()
  func read(_ from: Int, _ count: Int) throws -> Data {
    let before = calls.count
    let hit = try ranges.read(at: Int64(from), count: count, planned: count) { span in
      blocks[span]
    } fetch: { span in
      calls.append(span)
      let bytes = original.subdata(in: Int(span.lowerBound)..<Int(span.upperBound))
      blocks[span] = bytes
      return bytes
    }
    #expect(calls.count <= before + 1)
    return hit.data
  }
  _ = try read(0, 16384)
  _ = try read(32768, 16384)
  let mixed = try read(6000, 36000)
  #expect(mixed == original.subdata(in: 6000..<42000))
  #expect(calls.last == 16384..<32768)
  _ = try read(1025, 47000)
  #expect(calls.count == 3)
  ranges.select("cafe\u{301}", entry: entry)
  _ = try read(0, 8192)
  #expect(calls.count == 4)
  var newer = entry
  newer.etag = "\"new\""
  ranges.select("cafe\u{301}", entry: newer)
  _ = try read(0, 4096)
  #expect(calls.count == 5)
  blocks.removeAll()
  _ = try read(0, 4096)
  #expect(calls.count == 6)
  var seed: UInt64 = 1789
  for _ in 0..<600 {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1
    let start = Int((seed >> 16) % 100000)
    let length = Int(seed % 26000) + 1
    let result = try read(start, length)
    let correct = result == original.subdata(in: start..<(start + length))
    try #require(correct)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func webDAVVerifiedRanges() async throws {
  var p = Profile()
  p.name = "WebDAV ranges"
  p.kind = .dav
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  try await verifyRangeCache(Account(p), path: "video", requireStrong: true)
}

func verifyRangeCache(
  _ account: Account, path: String = "stream.bin", requireStrong: Bool = false
) async throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let disk = BlockCache(root: root)
  disk.configure(bytes: 16 << 20)
  let storage = try Storage(account, blockKiB: 64, cache: disk, memory: ReadMemory(bytes: 4 << 20))
  let entry = try await storage.stat(path)
  let mib = 1 << 20
  // WsgiDAV may supply an unquoted token. The absence of a strong ETag
  // must cause a fresh read even when an overlapping block was just read.
  if !entry.versioned {
    try #require(account.profile.kind == .dav && !requireStrong)
    let bytes = try await storage.read(path, entry: entry, at: 0, count: mib)
    let part = try await storage.read(path, entry: entry, at: 17, count: mib - 17)
    #expect(part == bytes.dropFirst(17))
    let stats = await storage.statistics()
    #expect(stats.bytes == Int64(mib * 2 - 17))
    #expect(stats.diskHits == 0 && stats.ssdBytes == 0)
    print("PASS WebDAV bypasses disk cache without strong ETag")
    return
  }
  for index in 0..<4 {
    _ = try await storage.read(entry.name, entry: entry, at: Int64(index * mib), count: mib)
  }
  let cold = await storage.statistics()
  for offset in [2051, mib / 2, mib + 3, 2 * mib - 17] {
    let value = try await storage.read(entry.name, entry: entry, at: Int64(offset), count: mib)
    let valid = value.enumerated().allSatisfy {
      $0.element == UInt8(truncatingIfNeeded: $0.offset + offset)
    }
    try #require(valid)
  }
  let warm = await storage.statistics()
  #expect(warm.bytes == cold.bytes && warm.requests == cold.requests)
  #expect(warm.diskHits == cold.diskHits + 4)
  let slot = try #require(
    BlockCache.key(profile: account.profile, path: entry.name, entry: entry, at: 0, count: mib))
  try Data(repeating: 0, count: mib + 32).write(to: root.appendingPathComponent(slot))
  let restored = try await storage.read(entry.name, entry: entry, at: 17, count: mib)
  #expect(restored.first == 17 && restored.last == 16)
  let repaired = await storage.statistics()
  #expect(repaired.bytes == cold.bytes + Int64(mib - 17))
  print("PASS overlapping verified SSD reads and corrupted prefix", account.profile.kind)
  try await checkVolumeCacheBypass(account, path: path, base: root)
}

@Test func verifiedReuseProtectsHotBlocksWithoutPinningOrTouchingFiles() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let cache = BlockCache(root: root)
  let slot = 4096 + 32
  cache.configure(bytes: slot * 4)
  var profile = Profile()
  profile.kind = .s3
  func key(_ number: Int, version: String = "1") throws -> String {
    try #require(
      BlockCache.key(
        profile: profile, path: "video",
        entry: Entry(name: "video", size: 1 << 24, etag: "\"\(version)\""),
        at: Int64(4096 * number), count: 4096))
  }
  let body = Data(repeating: 0x7f, count: 4096)
  let hot = try key(0)
  cache.put(body, for: hot)
  let file = root.appendingPathComponent(hot)
  let stamp = try file.resourceValues(forKeys: [.contentModificationDateKey])
    .contentModificationDate
  for _ in 0..<3 { #expect(cache.get(hot, count: 4096) == body) }
  for i in 1...120 {
    cache.put(body, for: try key(i))
    #expect(cache.byteCount <= slot * 4)
  }
  #expect(cache.get(hot, count: 4096) == body)
  #expect(try cache.get(key(0, version: "2"), count: 4096) == nil)
  #expect(
    try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == stamp
  )
  for i in 121...127 {
    cache.put(body, for: try key(i))
    #expect(try cache.get(key(i), count: 4096) == body)
  }
  #expect(cache.get(hot, count: 4096) == nil)
  let last = try key(127)
  let restored = BlockCache(root: root)
  restored.configure(bytes: slot * 4)
  #expect(restored.get(last, count: 4096) == body)
  restored.put(body, for: last)
  #expect(restored.byteCount == 4 * slot)
  try Data(count: slot).write(to: root.appendingPathComponent(last))
  #expect(restored.get(last, count: 4096) == nil)
  try fm.removeItem(at: root.appendingPathComponent(last))
  #expect(restored.get(last, count: 4096) == nil)
  #expect(restored.byteCount == 3 * slot)
  restored.configure(bytes: slot)
  #expect(restored.byteCount == slot)
  restored.purge()
  #expect(restored.byteCount == 0)
}
