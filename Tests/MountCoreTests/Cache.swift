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
