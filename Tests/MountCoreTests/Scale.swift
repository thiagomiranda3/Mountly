import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_SCALE_PORT"] != nil))
func scaleSFTP() async throws {
  let env = ProcessInfo.processInfo.environment
  var p = Profile()
  p.name = "Bench-" + String(p.id.uuidString.prefix(6))
  p.user = "fixture"
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_SCALE_PORT"].flatMap(Int.init))
  p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
  p.key = try #require(env["MOUNTLY_TEST_KEY"])
  let client = try Storage(Account(p))
  let big = try await client.stat("large")
  #expect(big.size == 100 << 30)
  let ranged = try await client.read("large", entry: big, at: 50 << 30, count: 1 << 20)
  #expect(ranged.first == 88 && ranged.count == 1 << 20)
  let stream = try await client.stat("stream")
  for size in [256 << 10, 1 << 20, 4 << 20] {
    var pos: Int64 = 0
    let start = Date()
    while pos < stream.size {
      let bytes = try await client.read("stream", entry: stream, at: pos, count: size)
      guard bytes.count == size else { throw Failure("Short read") }
      pos += Int64(bytes.count)
    }
    print("Mountly SFTP 128MiB", size, Date().timeIntervalSince(start), "seconds")
  }
  let start = Date()
  let many = try await client.list("many")
  #expect(many.count == 100000)
  print("Mountly SFTP 100k", Date().timeIntervalSince(start), "seconds")
  let prior = try await client.metrics().0
  let cached = Date()
  for _ in 0..<100 { _ = try await client.list("many") }
  #expect(try await client.metrics().0 == prior)
  print("100 cached listings", Date().timeIntervalSince(cached), "seconds")
}
