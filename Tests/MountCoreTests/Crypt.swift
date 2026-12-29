import Foundation
import Testing

@testable import MountCore

@Test func cryptPolicy() throws {
  var p = Profile()
  p.name = "Vault"
  p.kind = .crypt
  p.host = "example"
  p.localDisk = false
  try p.validate()
  #expect(p.usesLocalDisk && !p.writableDisk && !p.canWrite)
  let storage = try Storage(Account(p))
  #expect(throws: Failure.self) { try Bridge(storage) }
  let entry = Entry(name: "file", size: 1, etag: "\"version\"")
  #expect(BlockCache.key(profile: p, path: entry.name, entry: entry, at: 0, count: 1) == nil)
  var sub = try Account(p).scoped(to: "private/folder")
  #expect(sub.profile.name.isEmpty && sub.profile.root == "private/folder")
  sub.profile.name = "Vault"
  #expect(
    try ConnectionTemplate.read(ConnectionTemplate(sub.profile).encoded()).profile.root.isEmpty)
  for feature in [
    \Profile.localEdits, \Profile.autoUpload, \Profile.keepDrafts, \Profile.recordActivity,
  ] {
    var invalid = p
    invalid[keyPath: feature] = true
    #expect(throws: Failure.self) { try Storage(Account(invalid)) }
  }
  p.readOnly = false
  #expect(throws: Failure.self) { try Storage(Account(p)) }
}

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CRYPT_FIXTURE"] != nil))
  func cryptFixture() async throws {
    let env = ProcessInfo.processInfo.environment
    let config = URL(filePath: try #require(env["MOUNTLY_CRYPT_FIXTURE"]))
    let binary = URL(filePath: try #require(env["MOUNTLY_RCLONE"]))
    let base = config.deletingLastPathComponent()
    let expected = try Data(contentsOf: base.appending(path: "source"))
    var p = Profile()
    p.name = "Vault " + String(p.id.uuidString.prefix(6))
    p.kind = .crypt
    p.hideLocalDisk = true
    p.host = "wrong"
    #expect(throws: Failure.self) {
      try Rclone(profile: p, binary: binary, config: config).verify()
    }
    p.host = "vault"
    let client = try Rclone(profile: p, binary: binary, config: config)
    try client.verify()
    #expect(throws: Failure.self) { try client.list("", remaining: 1) }
    let folder = try #require(try client.list("").first { $0.directory })
    let file = try #require(try client.list(folder.name).first { $0.size > 0 })
    let path = folder.name + "/" + file.name
    #expect(path == "Café/Água.bin")
    #expect(file.size == expected.count)
    let start = ContinuousClock.now
    for offset in [0, 17, 65531, 1_048_575, expected.count - 137] {
      let end = min(expected.count, offset + 131_101)
      let part = try client.read(path, at: Int64(offset), count: end - offset)
      #expect(part == expected[offset..<end])
    }
    print("crypt 5 range reads \(start.duration(to: .now))")
    #expect(throws: Failure.self) { try client.read(path, at: file.size - 1, count: 2) }
    var account = Account(p)
    account.fixtureRemote = client
    let cache = BlockCache(root: base.appending(path: "ssd"))
    cache.configure(bytes: 8 << 20)
    let storage = try Storage(account, idleSeconds: 1, cache: cache)
    await #expect(throws: Failure.self) { try await storage.apply(.delete, to: path) }
    let bulk = BulkReader()
    let pipe = try #require(
      bulk.start(
        account: account, path: path, entry: file, range: 13..<(file.size - 19), cloud: client))
    defer { pipe.cancel() }
    var cursor = 13
    for try await bytes in pipe.stream {
      #expect(bytes == expected[cursor..<(cursor + bytes.count)])
      cursor += bytes.count
      pipe.acknowledge(bytes)
    }
    #expect(cursor == expected.count - 19 && bulk.totals.0 == 1)
    if env["MOUNTLY_CRYPT_MOUNT"] == "1" {
      let bridge = try await Bridge.local(storage)
      defer { bridge.stop() }
      let point = try await Mount.attach(bridge, base: base.appending(path: "volumes"))
      do {
        let info = try point.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeIsLocalKey])
        #expect(info.volumeIsReadOnly == true && info.volumeIsLocal == true)
        let begin = ContinuousClock.now
        let actual = try Data(contentsOf: point.appending(path: path))
        #expect(expected == actual)
        print("crypt mounted \(actual.count) bytes \(begin.duration(to: .now))")
        #expect(try Data(contentsOf: point.appending(path: "empty")).isEmpty)
        try await Task.sleep(for: .milliseconds(1500))
        let before = await storage.statistics()
        try await Task.sleep(for: .seconds(2))
        let after = await storage.statistics()
        #expect(after.requests == before.requests && !after.streaming && !after.connected)
        #expect(after.volumeBytes == 0 && after.diskHits == 0 && cache.byteCount == 0)
        print(
          "crypt idle requests \(after.requests - before.requests) block cache \(after.volumeBytes) SSD \(cache.byteCount)"
        )
      } catch { Issue.record(error) }
      try await Mount.ejectImage(point)
      rmdir(point.path)
    }
  }
#endif
