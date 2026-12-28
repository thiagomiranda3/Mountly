import Foundation
import Testing

@testable import MountCore

@Test func constrainedVolumesAndSharedReadPool() {
  let block = 1 << 20
  let pool = ReadMemory(bytes: 4 * block)
  let a = UUID()
  let b = UUID()
  let c = UUID()
  let bytes = Data(repeating: 42, count: block)
  let entry = Entry(name: "a", size: Int64(32 * block), etag: "\"version\"")
  func put(_ owner: UUID, _ budget: Int) {
    pool.put(owner, path: "a", entry: entry, at: 0, bytes: bytes, budget: budget)
  }
  put(a, block / 2)
  #expect(pool.capacity(a, budget: block / 2).bytes == 0)
  put(b, block)
  put(c, 2 * block)
  #expect(!pool.reservePair(b, budget: block))
  #expect(pool.reservePair(c, budget: 2 * block))
  #expect(!pool.reservePair(c, budget: 2 * block))
  #expect(pool.snapshot.bytes == 3 * block)
  put(c, 2 * block)
  #expect(pool.capacity(c, budget: 2 * block).room == 0)
  #expect(pool.get(b, path: "a", entry: entry, at: 0, count: 16) == bytes.prefix(16))
  #expect(pool.reservePair(a, budget: 4 * block))
  #expect(pool.snapshot.bytes == 4 * block)
  #expect(!pool.reservePair(b, budget: 4 * block))
  pool.releasePair(a)
  pool.adjust(.warning)
  #expect(pool.capacity(b, budget: 4 * block).room == 0)
  #expect(!pool.reservePair(a, budget: 4 * block))
  pool.adjust(.critical)
  #expect(pool.snapshot.bytes == 2 * block)  // in flight, no additional buffers
  pool.releasePair(c)
  #expect(pool.snapshot.bytes == 0)
  pool.adjust(.normal)
  put(b, block)
  #expect(pool.snapshot.bytes == block)
  pool.remove(b)
  #expect(pool.snapshot.bytes == 0)
  #expect(pool.snapshot.peak <= 4 * block)
}

@Test func selectedReadMemoryAppliesToRealStorageAndSurvivesCoding() async throws {
  let path = "Exemplos/100 GiB.bin"
  for setting in VolumeMemory.allCases {
    var p = Profile()
    p.kind = .demo
    p.name = "Trial"
    p.volumeMemory = setting
    p.localDisk = true
    let profile = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
    #expect(profile.volumeMemory == setting)
    let storage = try Storage(Account(profile), blockKiB: 0)
    let entry = try await storage.stat(path)
    for n in 0..<14 {
      let part = try await storage.read(path, entry: entry, at: Int64(n) << 19, count: 512 << 10)
      #expect(part.count == 512 << 10)
      let state = await storage.statistics()
      #expect(state.volumeLimit <= setting.bytes)
      #expect(state.volumeBytes <= setting.bytes)
      #expect(state.readAheadLimit <= setting.bytes)
    }
    let state = await storage.statistics()
    if setting == .disabled { #expect(state.memoryHits == 0) }
    if setting == .four && !state.memoryPressure { #expect(state.memoryHits > 0) }
    storage.refresh()
    let final = await storage.statistics()
    #expect(final.volumeBytes == 0)
  }
}

@Test func powerConservesOptionalWorkAndHonorsFixedWindows() {
  var p = Profile()
  p.kind = .s3
  p.localDisk = true
  let block = 1 << 20
  let normal = ReadPolicy(p, blockKiB: 0)
  #expect(normal.ceiling(power: true, pressure: false, room: 4 * block) == 4 * block)
  p.saveBattery = true
  let automatic = ReadPolicy(p, blockKiB: 0)
  #expect(automatic.ceiling(power: false, pressure: false, room: 4 * block) == 4 * block)
  #expect(automatic.ceiling(power: true, pressure: false, room: 4 * block) == block / 2)
  #expect(automatic.ceiling(power: false, pressure: true, room: 4 * block) == block / 2)
  #expect(!automatic.allowsParallel(power: true))
  #expect(automatic.allowsParallel(power: false))
  let fixed = ReadPolicy(p, blockKiB: 2048)
  #expect(fixed.ceiling(power: true, pressure: false, room: 4 * block) == 2 * block)
  #expect(fixed.ceiling(power: true, pressure: true, room: 0) == 0)
  p.volumeMemory = .one
  let small = ReadPolicy(p, blockKiB: 2048)
  #expect(!small.allowsParallel(power: false))
  #expect(small.ceiling(power: false, pressure: false, room: 4 * block) == block)
}

@Test @MainActor func mountsShareOnePowerObserverWithoutPolling() throws {
  weak var saved: PowerEvents?
  do {
    let first = PowerEvents.observe()
    let second = PowerEvents.observe()
    saved = first
    #expect(first === second)
    NotificationCenter.default.post(
      name: .NSProcessInfoPowerStateDidChange, object: ProcessInfo.processInfo)
    #expect(first.limited == second.limited)
  }
  #expect(saved == nil)
}

@Test func protectUnconsumedWindowWithoutPinningOrExceedingBudget() {
  let pool = ReadMemory(bytes: 4 << 20)
  let video = UUID()
  let scan = UUID()
  let pair = UUID()
  let data = Data(repeating: 92, count: 3 << 20)
  let entry = Entry(name: "video", size: Int64(data.count), etag: "\"v1\"")
  func prefetch() {
    pool.put(video, path: entry.name, entry: entry, at: 0, bytes: data, requested: 4096)
  }
  prefetch()
  pool.put(scan, path: "scan", entry: entry, at: 0, bytes: data)
  #expect(pool.snapshot.bytes == data.count)
  #expect(pool.capacity(scan, budget: 4 << 20).room == 1 << 20)
  #expect(!pool.reservePair(pair, budget: 4 << 20))
  #expect(
    pool.get(video, path: entry.name, entry: entry, at: 4096, count: 4096) == data.prefix(4096))
  #expect(!pool.reservePair(video, budget: 4 << 20))
  #expect(
    pool.get(video, path: entry.name, entry: entry, at: entry.size - 4096, count: 4096)
      == data.suffix(4096))
  #expect(pool.reservePair(pair, budget: 4 << 20))
  pool.releasePair(pair)
  prefetch()
  pool.adjust(.warning)
  #expect(pool.snapshot.bytes == 0)
  pool.adjust(.normal)
  prefetch()
  pool.adjust(.critical)
  #expect(pool.snapshot.bytes == 0 && pool.snapshot.peak <= 4 << 20)
}

@Test func pendingWindowExpiresWithoutTraffic() async throws {
  let pool = ReadMemory(bytes: 4 << 20)
  let data = Data(repeating: 92, count: 3 << 20)
  let entry = Entry(name: "idle", size: Int64(data.count), etag: "\"v1\"")
  pool.put(UUID(), path: entry.name, entry: entry, at: 0, bytes: data, requested: 4096)
  let waiting = UUID()
  #expect(!pool.reservePair(waiting, budget: 4 << 20))
  try await Task.sleep(for: .milliseconds(2100))
  #expect(pool.reservePair(waiting, budget: 4 << 20))
  pool.releasePair(waiting)
  #expect(pool.snapshot.bytes == 0)
}
