import Foundation
import Testing

@testable import MountCore

private func reader(memory: ReadMemory? = nil) throws -> Storage {
  var p = Profile()
  p.kind = .dav
  p.name = "Read tests"
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  if let memory { return try Storage(Account(p), memory: memory) }
  return try Storage(Account(p))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func interactiveWhileStreaming() async throws {
  let storage = try reader()
  let large = try await storage.stat("long")
  try #require(large.size == 100_000_000_000)
  let job = Task {
    try await storage.consume(large.name, entry: large, range: 0..<large.size) { part in
      #expect(!part.isEmpty)
    }
  }
  defer { job.cancel() }
  for _ in 0..<200 {
    if await storage.statistics().bytes > 0 { break }
    try await Task.sleep(for: .milliseconds(5))
  }
  let before = await storage.statistics()
  try #require(before.streaming && before.bytes > 0)
  var times = [Duration]()
  for _ in 0..<20 {
    storage.refresh()
    let start = ContinuousClock.now
    let items = try await storage.list("")
    let small = try #require(items.first { $0.name == "small" })
    let data = try await storage.networkRead(
      small.name, entry: small, at: 0, count: Int(small.size))
    times.append(.now - start)
    #expect(data.count == 4096 && data.first == 0 && data.last == 255)
    try await Task.sleep(for: .milliseconds(6))
  }
  let after = await storage.statistics()
  let progress = after.bytes - before.bytes - Int64(times.count * 4096)
  #expect(after.streaming && progress > 0)
  #expect(after.requests - before.requests == times.count * 2)
  print(
    "PASS 100 GB request, interactive list+read p95", times.sorted()[18], "bulk advanced", progress)
  job.cancel()
  await #expect(throws: CancellationError.self) { try await job.value }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func readAheadPatterns() async throws {
  // A deterministic transfer budget, independent of concurrent fixture tests.
  let storage = try reader(memory: ReadMemory(bytes: 4 << 20))
  for mode in ["preview", "sequential", "random"] {
    storage.refresh()
    let entry = try await storage.stat("video")
    let before = await storage.statistics()
    var offsets = [Int]()
    switch mode {
    case "preview":
      for section in 0..<4 {
        offsets += [section << 20, (section << 20) + 4096]
      }
    case "sequential": offsets = Array(stride(from: 0, to: Int(entry.size), by: 4096))
    default: offsets = (0..<16).map { (($0 * 137) % 1024) * 4096 }
    }
    let start = ContinuousClock.now
    for pos in offsets {
      let bytes = try await storage.read("video", entry: entry, at: Int64(pos), count: 4096)
      #expect(bytes.count == 4096 && bytes.first == 0 && bytes.last == 255)
    }
    let elapsed = ContinuousClock.now - start
    let after = await storage.statistics()
    let used = Int64(offsets.count * 4096)
    let over = after.bytes - before.bytes - used
    let calls = after.requests - before.requests
    print("MEASURE", mode, "time", elapsed, "requested", used, "extra", over, "calls", calls)
    #expect(over == 0)
    if mode == "sequential" { #expect(calls <= 12) }
  }
}

@Test func sequenceResets() {
  var ahead = ReadAhead()
  func request(_ index: Int, _ tag: String = "v1", _ file: String = "file") -> Int {
    let item = Entry(name: file, size: 8 << 20, etag: tag)
    return ahead.observe(
      path: file, entry: item, at: Int64(index * 4096), count: 4096, ceiling: 512 << 10)
  }
  #expect(request(0) == 4096)
  #expect(request(1) == 4096)
  #expect(request(2) == 128 << 10)
  #expect(request(3) == 512 << 10)
  #expect(request(100) == 4096)
  #expect(request(101) == 4096)
  #expect(request(102, "v2") == 4096)
  #expect(request(103, "v2") == 4096)
  #expect(request(104, "v2", "other") == 4096)
  #expect(request(2045) == 4096)
  #expect(request(2046) == 4096)
  #expect(request(2047) == 4096)
}

@Test func adaptiveMountReadAhead() throws {
  let mib = 1 << 20
  let item = Entry(name: "data", size: Int64(100 * mib), etag: "\"v1\"")
  var predictor = ReadAhead()
  func plan(_ offset: Int, _ bytes: Int = 1 << 20) -> Int {
    predictor.observe(
      path: "data", entry: item, at: Int64(offset), count: bytes,
      ceiling: 4 * mib, adaptive: true)
  }
  for n in 0..<5 { #expect(plan(n * mib) == mib) }
  #expect(plan(5 * mib) == 4 * mib)
  #expect(plan(50 * mib) == mib)
  for i in 0..<10 { #expect(plan(i * 4096, 4096) <= 512 << 10) }
  for n in 93..<98 { #expect(plan(n * mib) == mib) }
  #expect(plan(98 * mib) == 2 * mib)
  #expect(plan(99 * mib) == mib)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func readAheadWithOtherVolumes() async throws {
  let pool = ReadMemory(bytes: 4 << 20)
  let streaming = try reader(memory: pool)
  let entry = try await streaming.stat("video")
  let other = UUID()
  let slow = UUID()
  let chunk = Data(repeating: 0, count: 2 << 20)
  let start = await streaming.statistics()
  for position in stride(from: 0, to: entry.size, by: 4096) {
    let bytes = try await streaming.read(entry.name, entry: entry, at: position, count: 4096)
    #expect(bytes.count == 4096 && bytes.first == 0 && bytes.last == 255)
    if position % (32 << 10) == 8192 {
      // Unrelated scans should never push out the next bytes of this stream.
      pool.put(other, path: "scan", entry: entry, at: 0, bytes: chunk)
      if pool.reservePair(slow, budget: 4 << 20) { pool.releasePair(slow) }
    }
  }
  let end = await streaming.statistics()
  #expect(end.bytes - start.bytes == entry.size)
  #expect(end.requests - start.requests <= 12)
  #expect(pool.snapshot.peak <= 4 << 20)
  print(
    "PASS 4 MiB concurrent pool, sequential GETs", end.requests - start.requests,
    "excess bytes", end.bytes - start.bytes - entry.size)
}

@Test func adaptivePauseExcludesServerTime() throws {
  let mib = 1 << 20
  let item = Entry(name: "clip", size: Int64(100 * mib), etag: "\"stable\"")
  var predictor = ReadAhead()
  var time = ContinuousClock.now
  func read(_ index: Int, wait: Duration) -> Int {
    time += wait
    let result = predictor.observe(
      path: item.name, entry: item, at: Int64(index * mib), count: mib, ceiling: 4 * mib,
      adaptive: true, now: time)
    time += .seconds(1)
    predictor.delivered(at: time)
    return result
  }
  for i in 0..<5 { #expect(read(i, wait: .milliseconds(1)) == mib) }
  #expect(read(5, wait: .milliseconds(2)) == 4 * mib)
  for i in 6..<15 { #expect(read(i, wait: .milliseconds(200)) == mib) }
  for i in 15..<19 { #expect(read(i, wait: .milliseconds(2)) == mib) }
  #expect(read(19, wait: .milliseconds(5)) == 4 * mib)
}

@Test func hotRangeOverlapRequiresExactBytesAndVersion() {
  let memory = ReadMemory(bytes: 512)
  let owner = UUID()
  let path = "é"
  let entry = Entry(name: path, size: 1024, etag: "\"v1\"")
  let data = Data((0...255).map(UInt8.init))
  memory.put(owner, path: path, entry: entry, at: 64, bytes: data, requested: 32)
  #expect(memory.get(owner, path: path, entry: entry, at: 319, count: 8) == nil)
  #expect(memory.get(owner, path: path, entry: entry, at: 319, count: 8, allowPrefix: true) == Data([255]))
  #expect(memory.get(owner, path: path, entry: entry, at: 320, count: 8, allowPrefix: true) == nil)
  #expect(memory.get(owner, path: path, entry: entry, at: 63, count: 8, allowPrefix: true) == nil)
  let other = Entry(name: path, size: 1024, etag: "\"v2\"")
  #expect(memory.get(owner, path: path, entry: other, at: 316, count: 8, allowPrefix: true) == nil)
  #expect(memory.get(owner, path: "e\u{301}", entry: entry, at: 317, count: 8, allowPrefix: true) == nil)
  #expect(memory.get(owner, path: path, entry: entry, at: 64, count: 300, allowPrefix: true) == data)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func overlappingMemoryUsesOnlyMissingBytes() async throws {
  let storage = try reader(memory: ReadMemory(bytes: 4 << 20))
  let entry = try await storage.stat("video")
  let first = await storage.statistics()
  let offsets = [(0, 4096), (4096, 4096), (8192, 4096), (135093, 131_445)]
  for (offset, count) in offsets {
    let bytes = try await storage.read("video", entry: entry, at: Int64(offset), count: count)
    let wanted = Data((offset..<(offset + count)).map { UInt8(truncatingIfNeeded: $0) })
    try #require(bytes == wanted, "Overlap did not preserve every byte")
  }
  let after = await storage.statistics()
  #expect(after.bytes - first.bytes == 135093 + 131_445)
  #expect(after.memoryHits - first.memoryHits == 1)
  print("PASS overlapping RAM ranges, exact contents and no duplicate GET bytes")
}
