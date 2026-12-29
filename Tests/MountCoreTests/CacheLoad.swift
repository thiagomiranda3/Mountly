import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func existingBlockKeysUseExactLowercaseBytes() throws {
  let all = (0...255).map(UInt8.init)
  #expect(lowerHex(all) == all.map { String(format: "%02x", $0) }.joined())
  #expect(lowerHex(Data()) == "")
  var profile = Profile()
  profile.kind = .s3
  profile.bucket = "fixture"
  profile.root = "norte"
  profile.user = "reader"
  let path = "cafe\u{301}/ação"
  let entry = Entry(name: "ação", size: 4096, etag: "\"v1\"")
  let fields = [
    profile.id.uuidString, profile.kind.rawValue, profile.endpoint, String(profile.port),
    profile.destinationUser, profile.region, profile.bucket, profile.root, path, entry.etag,
    "4096", "0", "4096", profile.allowPlain ? "plain" : "secure",
  ]
  let expected = SHA256.hash(data: Data(fields.joined(separator: "\0").utf8))
    .map { String(format: "%02x", $0) }.joined()
  #expect(
    BlockCache.key(profile: profile, path: path, entry: entry, at: 0, count: 4096) == expected)
}

/// Opt in to run on an isolated, disposable local folder, never the user's SSD cache.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BLOCK_TRIAL"] == "1"))
func measureBlockCache() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let cache = BlockCache(root: root.appendingPathComponent("blocks"))
  var p = Profile()
  p.kind = .s3
  p.host = "fixture.invalid"
  p.bucket = "mountly-test"
  let entry = Entry(name: "file.bin", size: 1 << 30, etag: "\"version\"")
  func key(_ index: Int, _ count: Int) -> String {
    BlockCache.key(
      profile: p, path: "folder/file.bin", entry: entry, at: Int64(index * count), count: count)!
  }
  func micros(_ start: ContinuousClock.Instant) -> Int64 {
    let time = start.duration(to: .now).components
    return time.seconds * 1_000_000 + time.attoseconds / 1_000_000_000_000
  }
  cache.configure(bytes: 96 << 20, reserveBytes: 128 << 20)
  for i in 0..<4 {
    let began = ContinuousClock.now
    var sum = 0
    for index in 0..<20_000 { sum += Int(key(index, 4096).utf8.first ?? 0) }
    print("PASS cache keys", i, micros(began), sum)
    for (count, number) in [(4096, 512), (512 << 10, 64), (4 << 20, 16)] {
      let data = Data(repeating: UInt8(i), count: count)
      let keys = (0..<number).map { key($0, count) }
      let write = ContinuousClock.now
      for value in keys { cache.put(data, for: value) }
      let written = micros(write)
      try #require(cache.byteCount == number * (count + 32))
      let read = ContinuousClock.now
      for value in keys {
        guard cache.get(value, count: count) == data else {
          Issue.record("Missing block")
          return
        }
      }
      let checked = micros(read)
      let purge = ContinuousClock.now
      cache.purge()
      let removed = micros(purge)
      try #require(cache.byteCount == 0)
      print("PASS cache blocks", count, number, written, checked, removed)
    }
  }
}
