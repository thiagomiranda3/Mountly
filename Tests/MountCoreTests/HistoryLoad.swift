import Foundation
import Testing

@testable import MountCore

/// Read real, distinct files through DiskImages while the same volume
/// retrieves a historical version. The origin also checks every byte range.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_HISTORY_LOAD_PORT"] != nil))
func historyUnderLoad() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(
    filePath: try #require(env["MOUNTLY_HISTORY_LOAD_ROOT"]), directoryHint: .isDirectory)
  let mode = try #require(env["MOUNTLY_HISTORY_LOAD_MODE"])
  let n = try #require(Int(env["MOUNTLY_HISTORY_LOAD_BLOCKS"] ?? ""))
  try #require((8...256).contains(n))
  var p = Profile()
  p.kind = .s3
  p.bucket = "mountly-load"
  p.name = "History-" + String(UUID().uuidString.prefix(8))
  p.host = "127.0.0.1"
  p.port = try #require(Int(env["MOUNTLY_HISTORY_LOAD_PORT"] ?? ""))
  p.user = "fixture"
  p.allowPlain = true
  p.readOnly = true
  p.localDisk = true
  p.hideLocalDisk = true
  if mode == "limited" { p.bandwidth = 16_384 }
  if mode == "compact" { p.volumeMemory = .one }
  let account = Account(p, secret: "test-only")
  let held = mode == "serial" ? VersionLane(account: account, health: TransportHealth()) : nil
  if mode == "serial" { try #require(held != nil) }
  defer { withExtendedLifetime(held) {} }
  let storage = try Storage(account, blockKiB: 0, cache: BlockCache(root: root))
  if mode == "transport" {
    try await historyConnections(storage, blocks: n)
    return
  }
  let bridge = try await Bridge.local(storage)
  let point = try await Mount.attach(bridge, base: root)
  do {
    try await exerciseHistory(storage, at: point, root: root, mode: mode, blocks: n)
  } catch {
    try await Mount.ejectImage(point, owner: bridge)
    bridge.stop()
    rmdir(point.path)
    throw error
  }
  try await Mount.ejectImage(point, owner: bridge)
  bridge.stop()
  rmdir(point.path)
}

private func exerciseHistory(
  _ storage: Storage, at point: URL, root: URL, mode: String, blocks: Int
) async throws {
  let dest = root.appendingPathComponent("recovered.bin")
  let entry = Entry(name: "archive.bin", size: (Int64(blocks) << 20) + 317, etag: "\"snapshot\"")
  let version = S3Revision(
    id: "specific", path: entry.name, deleted: false, latest: false, entry: entry,
    target: storage.profile.recoveryTarget(entry.name))
  let control = DownloadControl()
  let start = ContinuousClock.now
  let download = Task {
    if mode != "idle" {
      try await storage.download(
        entry.name, to: dest, control: control, verifiedCopy: true, version: version
      ) { _, _ in }
    }
    return elapsedMS(since: start)
  }
  defer { download.cancel() }
  if mode != "idle" {
    let flag = root.appendingPathComponent("first-get")
    while !FileManager.default.fileExists(atPath: flag.path) {
      try #require(start.duration(to: .now) < .seconds(8))
      try await Task.sleep(for: .milliseconds(5))
    }
  }
  if ["pause", "reset", "changed", "cut", "cancel"].contains(mode) {
    switch mode {
    case "pause": control.pause()
    case "reset": storage.resetSession()
    case "cancel": control.cancel()
    default: break
    }
    try Data().write(to: root.appendingPathComponent("release"), options: .withoutOverwriting)
    if mode == "pause" {
      let began = ContinuousClock.now
      while await storage.statistics().streaming {
        try #require(began.duration(to: .now) < .seconds(4))
        try await Task.sleep(for: .milliseconds(10))
      }
      try await Task.sleep(for: .milliseconds(100))
      #expect(await storage.statistics().volumeBytes == 0)
      #expect(!FileManager.default.fileExists(atPath: dest.path))
      control.resume()
    } else {
      if mode == "cancel" {
        await #expect(throws: CancellationError.self) { try await download.value }
      } else {
        await #expect(throws: Failure.self) { try await download.value }
      }
      #expect(!FileManager.default.fileExists(atPath: dest.path))
      let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
        .filter { $0.hasSuffix(".partial") }
      #expect(leftovers.isEmpty)
      let stats = await storage.statistics()
      #expect(!stats.streaming && stats.volumeBytes == 0)
      let file = point.appendingPathComponent("Live-00.bin")
      #expect(try Data(contentsOf: file) == Data(repeating: 128, count: 64 << 10))
      print("PASS interrupted historical copy, original mounted file intact", mode)
      return
    }
  }
  var samples = [[Double]]()
  for index in 0..<16 {
    let file = point.appendingPathComponent(String(format: "Live-%02d.bin", index))
    let began = ContinuousClock.now
    let data = try Data(contentsOf: file)
    let ms = elapsedMS(since: began)
    let matches = data == Data(repeating: UInt8(128 + index), count: 64 << 10)
    try #require(matches)
    samples.append([elapsedMS(since: start) - ms, ms])
    try await Task.sleep(for: .milliseconds(40))
  }
  let duration = try await download.value
  var report = samples
  report.append([duration, Double(storage.transportHealth.operations["GET"] ?? 0)])
  try JSONEncoder().encode(report).write(
    to: root.appendingPathComponent("readings.json"), options: .withoutOverwriting)
}

private func elapsedMS(since start: ContinuousClock.Instant) -> Double {
  let parts = start.duration(to: .now).components
  return 1000 * Double(parts.seconds) + 1e-15 * Double(parts.attoseconds)
}

@Test func foregroundReadPriorityEndsWithoutPolling() {
  var demand = RangeTraffic()
  let now = ContinuousClock.now
  #expect(!demand.needsQueue(now: now))
  demand.beginRead()
  demand.beginRead()
  demand.endRead(now: now)
  #expect(demand.needsQueue(now: now + .seconds(1)))
  demand.endRead(now: now + .seconds(2))
  #expect(demand.needsQueue(now: now + .milliseconds(2299)))
  #expect(!demand.needsQueue(now: now + .milliseconds(2300)))
}

/// A warm listing, a version HEAD, alternating 1 MiB ranges on the
/// existing two queues and a final uncached listing. No mounting or writes.
private func historyConnections(_ storage: Storage, blocks: Int) async throws {
  let first = try await storage.list("")
  let entry = Entry(name: "archive.bin", size: (Int64(blocks) << 20) + 317, etag: "\"snapshot\"")
  let revision = S3Revision(
    id: "specific", path: entry.name, deleted: false, latest: false, entry: entry,
    target: storage.profile.recoveryTarget(entry.name))
  let read = VersionRead(
    revision, on: storage, generation: storage.sessionGeneration, control: DownloadControl())
  let lane = try #require(try await storage.acquireVersionLane())
  let start = try CatalogIdle()
  let begin = ContinuousClock.now
  _ = try await storage.versionData(read, offset: 0, count: 0)
  var high = start.memory
  for block in 0...blocks {
    let offset = Int64(block) << 20
    let n = block == blocks ? 317 : (1 << 20)
    let data: Data
    if block.isMultiple(of: 2) {
      data = try await storage.versionData(read, offset: offset, count: n)
    } else {
      data = try await storage.extraRange(read, offset: offset, count: n, lane: lane)
    }
    try #require(data == Data(repeating: UInt8(truncatingIfNeeded: block), count: n))
    high = try max(high, CatalogIdle().memory)
  }
  storage.refresh()
  let last = try await storage.list("")
  #expect(first == last && first.count == 17)
  let finished = try CatalogIdle()
  let stats = await storage.statistics()
  #expect(!stats.streaming && stats.bytes == entry.size)
  #expect(stats.requests == blocks + 4)
  print(
    "VERSION_CHANNEL ms=\(elapsedMS(since: begin)) cpu_us=\(finished.cpu - start.cpu)",
    "memory_delta=\(high - start.memory) requests=\(stats.requests)")
}
