import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
func integrityFreshReadback() async throws {
  let ports = try #require(ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"])
    .split(separator: ",").compactMap { Int($0) }
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let payload = root.appending(path: "source")
  let count = (12 << 20) + 131
  let content = Data(repeating: 13, count: count)
  try content.write(to: payload)
  let digest = try fileDigest(payload)
  var p = Profile()
  p.name = "Independent readback"
  p.kind = .s3
  p.host = "127.0.0.1"
  p.port = ports[3]
  p.user = "fixture"
  p.allowPlain = true
  p.readOnly = false
  p.root = "prefix/Integrity-S3"
  p.bucket = "mountly-test"
  let account = Account(p, secret: "test-only")
  let cache = BlockCache(root: root.appending(path: "blocks"))
  cache.configure(bytes: 32 << 20)
  let client = try Storage(account, cache: cache)
  let writer = try Storage(account)
  let name = "verify-upload.bin"
  let start = ContinuousClock.now
  try await client.apply(.put(payload, nil), to: name)
  let elapsed = start.duration(to: .now)
  let entry = try await client.stat(name)
  #expect(entry.versioned && entry.size == count)
  let reads = await client.statistics()
  let cached = try await client.read(name, entry: entry, at: 0, count: 64 << 10)
  #expect(cached == content.prefix(cached.count))
  #expect(cache.byteCount > 0)
  let before = await client.statistics()
  #expect(try await Data(client.verifyUpload(name, entry: entry)) == digest)
  let after = await client.statistics()
  print(
    "Readback verification calls \(after.requests - before.requests) for \(after.bytes - before.bytes) bytes, publication total \(reads.requests) calls in \(elapsed)"
  )
  #expect(after.requests - before.requests == 1)
  #expect(after.bytes - before.bytes == count)
  #expect(after.diskHits == before.diskHits && after.memoryHits == before.memoryHits)
  // Hold the normal lane open like a slow Finder reader. A verification
  // must not subscribe to it or stall behind its backpressure.
  let other = try Storage(account)
  _ = try await other.stat(name)
  let ticket = try #require(
    try await other.openStream(
      name, entry: entry, range: 0..<entry.size,
      session: other.sessionGeneration))
  defer { ticket.cancel() }
  let occupied = await other.statistics()
  #expect(occupied.streaming)
  #expect(try await Data(other.verifyUpload(name, entry: entry)) == digest)
  let checked = await other.statistics()
  #expect(checked.streaming && checked.requests == occupied.requests + 4)
  ticket.cancel()
  try Data(repeating: 29, count: count).write(to: payload)
  try await writer.apply(.put(payload, entry), to: name)
  await #expect(throws: Failure.self) {
    _ = try await client.verifyUpload(name, entry: entry)
  }
  client.refresh()
  let latest = try await client.stat(name)
  #expect(latest.size == entry.size && latest.etag != entry.etag)
  #expect(try await Data(client.verifyUpload(name, entry: latest)) == fileDigest(payload))
}
