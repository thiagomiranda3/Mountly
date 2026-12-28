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
  p.networkRule = .ethernet
  #expect(p.allowsAutomaticMount(cable) && !p.allowsAutomaticMount(wifi))
  p.networkRule = .standard
  #expect(!p.allowsAutomaticMount(metered))
  #expect(p.allowsAutomaticMount(wifi) && p.allowsAutomaticMount(cable))
  p.wifi = "Café"
  #expect(!p.allowsAutomaticMount(cable) && !p.allowsAutomaticMount(hidden))
  #expect(p.allowsAutomaticMount(wifi) && !p.allowsAutomaticMount(metered))
  p.wifi = "Cafe\u{301}"
  #expect(!p.allowsAutomaticMount(wifi))
  let restored = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
  #expect(restored.networkRule == .standard && restored.conditionalMount)
}
