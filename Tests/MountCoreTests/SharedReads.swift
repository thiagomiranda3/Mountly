import Foundation
import Testing

@testable import MountCore

private actor Gate {
  private(set) var calls = 0
  private var open = false
  private var waiter: CheckedContinuation<Void, Never>?
  func arrive() async {
    calls += 1
    if !open { await withCheckedContinuation { waiter = $0 } }
  }
  func release() {
    open = true
    waiter?.resume()
    waiter = nil
  }
}

private func until(_ condition: () async -> Bool) async throws {
  for _ in 0..<500 {
    if await condition() { return }
    try await Task.sleep(for: .milliseconds(2))
  }
  throw Failure("Timed out waiting for reader")
}

func verifySharedRanges(_ source: Account? = nil) async throws {
  var profile = Profile()
  profile.kind = .demo
  profile.name = "Shared reads"
  let storage = try Storage(source ?? Account(profile, secret: ""), blockKiB: 64)
  let entry: Entry
  if source != nil {
    entry = try await storage.stat("stream.bin")
  } else {
    entry = Entry(name: "stream.bin", size: 4 << 20, etag: "\"v1\"")
  }
  try #require(entry.versioned)
  let gate = Gate()
  let reads = DiskReads { store, path, item, offset, count in
    await gate.arrive()
    if source != nil {
      return try await store.read(
        path, entry: item, at: Int64(offset), count: count, checkVersion: true)
    }
    return Data((offset..<(offset + count)).map { UInt8(truncatingIfNeeded: $0) })
  }
  defer { Task { await gate.release() } }
  let baseline = await storage.statistics()
  let count = 1 << 20
  func read(_ start: Int, _ n: Int) -> Task<Data, Error> {
    Task { try await reads.get(storage, path: entry.name, entry: entry, offset: start, count: n) }
  }
  let first = read(0, count)
  try await until { await gate.calls == 1 }
  let second = read(0, count)
  let third = read(511, 4096)
  let fourth = read(0, count)
  try await until { await reads.waiting == 4 }
  first.cancel()
  try await until { await reads.waiting == 3 }
  await #expect(throws: CancellationError.self) { try await first.value }
  await gate.release()
  let expected = Data((0..<count).map { UInt8(truncatingIfNeeded: $0) })
  #expect(try await second.value == expected)
  #expect(try await fourth.value == expected)
  #expect(try await third.value == expected.subdata(in: 511..<(511 + 4096)))
  #expect(await gate.calls == 1)
  #expect(await reads.waiting == 0)
  if source != nil {
    let after = await storage.statistics()
    #expect(after.requests - baseline.requests == 1)
    #expect(after.bytes - baseline.bytes == Int64(count))
    let sample = storage.transportHealth
    #expect(sample.operations == ["GET": 1, "LIST": 1])
    #expect(sample.lastSuccess != nil && sample.firstByteUS != nil)
    #expect(sample.downloaded >= count && sample.failures == 0)
    storage.setBillingStart(now: true)
    #expect(storage.usage.custom && storage.usage.counts[.received] == 0)
    var changed = entry
    changed.etag = "\"wrong-version\""
    await #expect(throws: Failure.self) {
      try await storage.read(entry.name, entry: changed, at: 1, count: 128)
    }
    let failed = storage.transportHealth
    #expect(storage.usage.counts[.reads] == 1)
    storage.setBillingStart(now: false)
    #expect(!storage.usage.custom && storage.usage.counts[.reads] == 2)
    #expect(storage.usage.counts[.lists] == 1)
    #expect(failed.failures == 1 && failed.lastFailure != nil)
    #expect(failed.lastSuccess == sample.lastSuccess)
    storage.resetSession()
    #expect(await storage.statistics().connected == false)
    let report = storage.transportHealth.report(.s3, reservations: 0, pending: 0, freeBytes: nil)
    #expect(
      !report.contains("stream.bin") && !report.contains("127.0.0.1") && !report.contains("fixture")
    )
    #expect(storage.transportHealth == failed)
    #expect(await storage.statistics().requests == 3)
    print("PASS shared cold reads, one GET, one cancelled reader, three completed")
  }
}

@Test func sharedRanges() async throws {
  try await verifySharedRanges()
}

@Test func separateReadSessions() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Separate"
  let storage = try Storage(Account(p, secret: ""))
  let other = try Storage(Account(p, secret: ""))
  let gate = Gate()
  let reads = DiskReads { store, _, entry, _, count in
    await gate.arrive()
    if entry.etag == "\"v2\"" { throw Failure("Changed", 412) }
    return Data(repeating: store === storage ? 1 : 2, count: count)
  }
  defer { Task { await gate.release() } }
  func read(_ client: Storage, _ version: String) -> Task<Data, Error> {
    let entry = Entry(name: "same", size: 100, etag: version)
    return Task { try await reads.get(client, path: entry.name, entry: entry, offset: 0, count: 8) }
  }
  let first = read(storage, "\"v1\"")
  try await until { await gate.calls == 1 }
  let second = read(other, "\"v1\"")
  let third = read(storage, "\"v2\"")
  storage.resetSession()
  let fourth = read(storage, "\"v1\"")
  try await until { await reads.waiting == 4 }
  await gate.release()
  #expect(try await first.value == Data(repeating: 1, count: 8))
  #expect(try await second.value == Data(repeating: 2, count: 8))
  await #expect(throws: Failure.self) { try await third.value }
  #expect(try await fourth.value == Data(repeating: 1, count: 8))
  #expect(await gate.calls == 4)
}
