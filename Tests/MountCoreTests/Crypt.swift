import Foundation
import Synchronization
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
  #expect(!p.kind.cloudNetworkReader)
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
    let original = base.appending(path: "source")
    let source = try FileHandle(forReadingFrom: original)
    defer { try? source.close() }
    let length = try Int(source.seekToEnd())
    let window = Int(env["MOUNTLY_CRYPT_WINDOW"] ?? "0") ?? 0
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
    let folder = try #require(try client.list("").first { $0.directory && $0.name == "Café" })
    let file = try #require(try client.list(folder.name).first { $0.size > 0 })
    let path = folder.name + "/" + file.name
    #expect(path == "Café/Água.bin")
    #expect(file.size == length)
    let start = ContinuousClock.now
    for offset in [0, 17, 65531, 1_048_575, length - 137] {
      let end = min(length, offset + 131_101)
      let part = try client.read(path, at: Int64(offset), count: end - offset)
      try source.seek(toOffset: UInt64(offset))
      #expect(try source.read(upToCount: end - offset) == part)
    }
    print("crypt 5 range reads \(start.duration(to: .now))")
    #expect(throws: Failure.self) { try client.read(path, at: file.size - 1, count: 2) }
    var account = Account(p)
    account.fixtureRemote = client
    let cache = BlockCache(root: base.appending(path: "ssd"))
    cache.configure(bytes: 8 << 20)
    let storage = try Storage(account, idleSeconds: 1, blockKiB: window, cache: cache)
    await #expect(throws: Failure.self) { try await storage.apply(.delete, to: path) }
    let bulk = BulkReader()
    let pipe = try #require(
      bulk.start(
        account: account, path: path, entry: file, range: 13..<(file.size - 19), cloud: client))
    defer { pipe.cancel() }
    var cursor = 13
    try source.seek(toOffset: UInt64(cursor))
    for try await bytes in pipe.stream {
      #expect(try source.read(upToCount: bytes.count) == bytes)
      cursor += bytes.count
      pipe.acknowledge(bytes)
    }
    #expect(cursor == length - 19 && bulk.totals.0 == 1)
    if env["MOUNTLY_CRYPT_MOUNT"] == "1" {
      let bridge = try await Bridge.local(storage)
      defer { bridge.stop() }
      let point = try await Mount.attach(bridge, base: base.appending(path: "volumes"))
      do {
        let info = try point.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeIsLocalKey])
        #expect(info.volumeIsReadOnly == true && info.volumeIsLocal == true)
        if let wide = env["MOUNTLY_CRYPT_WIDE"].flatMap(Int.init), wide > 0 {
          try #require(wide == 16385)
          let image = try #require(bridge.image)
          try #require(image.isHFS && !image.usesTemporaryIndex && image.catalog == nil)
          let names = try FileManager.default.contentsOfDirectory(
            atPath: point.appending(path: "Wide").path)
          let expected = (0..<wide).map { String(format: "índice-%05d", $0) }
          try #require(names.count == wide && Set(names) == Set(expected))
          print("CRYPT_INDEX", names.count, "in-memory")
        }
        let initial = storage.transportHealth
        let snapshot = try ProcessSample()
        let copy = base.appending(path: "mounted-copy")
        let begin = ContinuousClock.now
        let requests = Mutex<[Int: Int]>([:])
        storage.readActivity.observeRequests { range in
          requests.withLock { $0[range.count, default: 0] += 1 }
        }
        let method = env["MOUNTLY_CRYPT_METHOD"] ?? "manager"
        switch method {
        case "reader":
          let input = try FileHandle(forReadingFrom: point.appending(path: path))
          defer { try? input.close() }
          try Data().write(to: copy, options: .withoutOverwriting)
          let output = try FileHandle(forWritingTo: copy)
          defer { try? output.close() }
          var more = true
          while more {
            more = try autoreleasepool {
              guard let bytes = try input.read(upToCount: 8 << 20), !bytes.isEmpty else {
                return false
              }
              try output.write(contentsOf: bytes)
              return true
            }
          }
          try output.synchronize()
        case "offline":
          try await storage.download(
            path, to: copy, control: DownloadControl(), verifiedCopy: true
          ) { _, _ in }
        default:
          try FileManager.default.copyItem(at: point.appending(path: path), to: copy)
        }
        let elapsed = begin.duration(to: .now)
        let sample = try ProcessSample()
        let actual = storage.transportHealth
        let calls = actual.operations["GET", default: 0] - initial.operations["GET", default: 0]
        let received = actual.downloaded - initial.downloaded
        print(
          "CRYPT_COPY", method, length, "window", window, "limit", storage.imageReadLimit,
          "GETs", calls, "received", received, "elapsed", elapsed,
          "swift_cpu_us", sample.cpu - snapshot.cpu, "footprint", sample.memory, "peak_rss",
          sample.peak)
        let usage = storage.imageTransfers.usage
        print(
          "CRYPT_DEMAND", requests.withLock { $0 }, "reserved_peak", usage.peak,
          "footprint_before", snapshot.memory)
        #expect(calls > 0 && received >= length)
        if method == "offline" {
          #expect(calls == 2 && received == 2 * length)
        }
        #expect(try fileDigest(copy) == fileDigest(original))
        #expect(try Data(contentsOf: point.appending(path: "empty")).isEmpty)
        try await Task.sleep(for: .milliseconds(1500))
        let before = await storage.statistics()
        try await Task.sleep(for: .seconds(2))
        let after = await storage.statistics()
        #expect(after.requests == before.requests && !after.streaming && !after.connected)
        #expect(after.volumeBytes == 0 && after.diskHits == 0 && cache.byteCount == 0)
        #expect(storage.imageTransfers.usage.active == 0)
        let idle = try ProcessSample()
        print(
          "CRYPT_IDLE", "footprint", idle.memory, "reserved", storage.imageTransfers.usage.active)
        print(
          "crypt idle requests \(after.requests - before.requests) block cache \(after.volumeBytes) SSD \(cache.byteCount)"
        )
      } catch { Issue.record(error) }
      try await Mount.ejectImage(point, owner: bridge)
      rmdir(point.path)
    }
  }
#endif
