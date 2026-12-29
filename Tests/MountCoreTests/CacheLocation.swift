import Foundation
import Testing

@testable import MountCore

private func locationFixture(_ operation: (URL, BlockCache) throws -> Void) throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try fm.createDirectory(at: base, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: base) }
  try operation(base, BlockCache(root: base.appendingPathComponent("default")))
}

@Test func cacheLocationCreatesOnlyAfterReview() throws {
  try locationFixture { base, _ in
    let fm = FileManager.default
    let target = base.appendingPathComponent("café & 🚢", isDirectory: true)
    try fm.createDirectory(at: target, withIntermediateDirectories: false)
    let choice = try CacheLocation.Review(target)
    #expect(throws: Failure.self) { try choice.exclude([choice.parent]) }
    #expect(throws: Failure.self) {
      try choice.exclude([choice.parent.deletingLastPathComponent()])
    }
    try choice.exclude([URL(filePath: choice.parent.path + "2")])
    #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    let moved = base.appendingPathComponent("previous")
    try fm.moveItem(at: target, to: moved)
    try fm.createDirectory(at: target, withIntermediateDirectories: false)
    #expect(throws: Failure.self) { try choice.create() }
    #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: moved.path).isEmpty)
    let link = base.appendingPathComponent("shortcut")
    try fm.createSymbolicLink(at: link, withDestinationURL: moved)
    #expect(throws: Failure.self) { try CacheLocation.Review(link) }
    #expect(throws: Failure.self) {
      try CacheLocation.Review(URL(string: "https://fixture.invalid")!)
    }
    let saved = try CacheLocation.Review(target).create()
    #expect(saved.available)
    let bytes = try PropertyListEncoder().encode(saved)
    let reopened = try PropertyListDecoder().decode(CacheLocation.self, from: bytes)
    #expect(saved == reopened && reopened.available)
    let attrs = try fm.attributesOfItem(atPath: reopened.directory.path)
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
  }
}

@Test func cacheLocationSwitchIsIndependentAndLazy() throws {
  try locationFixture { base, cache in
    let key = String(repeating: "1", count: 64)
    let block = Data(repeating: 0x77, count: 4096)
    let selected = try CacheLocation.Review(base).create()
    cache.configure(bytes: 1 << 20)
    let old = try #require(cache.ticket)
    cache.put(block, for: key, ticket: old)
    cache.configure(bytes: 1 << 20, location: selected)
    #expect(cache.byteCount == 0)
    #expect(cache.get(key, count: 4096) == nil)
    cache.put(block, for: key, ticket: old)
    #expect(cache.byteCount == 0)
    cache.put(block, for: key)
    #expect(cache.get(key, count: 4096) == block)
    let location = selected.directory.appendingPathComponent(key)
    #expect(FileManager.default.fileExists(atPath: location.path))
    cache.configure(bytes: 0, location: selected)
    #expect(!cache.enabled)
    #expect(cache.get(key, count: 4096) == nil)
    cache.configure(bytes: 1 << 20, location: selected)
    #expect(cache.byteCount == 0)
    #expect(cache.get(key, count: 4096) == block)
    #expect(cache.byteCount == block.count + 32)
    #expect(cache.purge())
    #expect(!FileManager.default.fileExists(atPath: location.path))
    cache.configure(bytes: 1 << 20)
    #expect(cache.get(key, count: 4096) == block)
  }
}

@Test func cacheLocationRejectsFolderSubstitutionAndResumesOriginal() throws {
  try locationFixture { base, cache in
    let fm = FileManager.default
    let choice = try CacheLocation.Review(base).create()
    let key = String(repeating: "2", count: 64)
    let block = Data(repeating: 0x31, count: 4096)
    cache.configure(bytes: 1 << 20, location: choice)
    cache.put(block, for: key)
    let path = choice.directory
    let previous = base.appendingPathComponent("saved")
    try fm.moveItem(at: path, to: previous)
    try fm.copyItem(at: previous, to: path)
    #expect(!choice.available)
    #expect(cache.get(key, count: 4096) == nil)
    #expect(cache.ticket == nil)
    cache.put(block, for: String(repeating: "f", count: 64))
    #expect(!cache.purge())
    #expect(try fm.contentsOfDirectory(atPath: path.path) == [key])
    try fm.removeItem(at: path)
    try fm.createSymbolicLink(at: path, withDestinationURL: previous)
    cache.reconsiderVolume()
    #expect(cache.get(key, count: 4096) == nil)
    #expect(!cache.purge())
    try fm.removeItem(at: path)
    try fm.moveItem(at: previous, to: path)
    cache.reconsiderVolume()
    #expect(cache.get(key, count: 4096) == block)
    #expect(!fm.fileExists(atPath: cache.root.path))
  }
}

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CACHE_LAB"] != nil))
  func cacheVolumeReconnection() async throws {
    let fm = FileManager.default
    let base = URL(
      filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_CACHE_LAB"]),
      directoryHint: .isDirectory)
    let volume = base.appendingPathComponent("mounted", isDirectory: true)
    let initial = try CacheLocation.Review(volume).create()
    let saved = try PropertyListEncoder().encode(initial)
    let cache = BlockCache(root: base.appendingPathComponent("fallback"))
    let key = String(repeating: "1", count: 64)
    let second = String(repeating: "2", count: 64)
    let data = Data(repeating: 77, count: 65536)
    let untouched = initial.directory.appendingPathComponent("keep")
    try Data("unchanged".utf8).write(to: untouched, options: .withoutOverwriting)
    func step(_ name: String) async throws {
      try Data().write(
        to: base.appendingPathComponent(name + ".ready"), options: .withoutOverwriting)
      let resume = base.appendingPathComponent(name + ".resume")
      let start = ContinuousClock.now
      while !fm.fileExists(atPath: resume.path) {
        guard start.duration(to: .now) < .seconds(100) else { throw Failure(name) }
        try await Task.sleep(for: .milliseconds(25))
      }
      cache.reconsiderVolume()
    }
    cache.configure(bytes: 1 << 20, location: initial)
    let oldTicket = try #require(cache.ticket)
    cache.put(data, for: key)
    try #require(cache.get(key, count: data.count) == data)
    for event in ["offline", "other"] {
      try await step(event)
      #expect(!initial.available)
      #expect(cache.get(key, count: data.count) == nil)
      #expect(cache.ticket == nil)
      #expect(!cache.purge())
      cache.put(data, for: second, ticket: oldTicket)
      cache.put(data, for: second)
      #expect(cache.byteCount == 0)
      #expect(!fm.fileExists(atPath: cache.root.path))
    }
    try await step("original")
    let reopened = try PropertyListDecoder().decode(CacheLocation.self, from: saved)
    try #require(reopened.available)
    #expect(cache.get(key, count: data.count) == data)
    #expect(cache.ticket != oldTicket)
    cache.put(data, for: second, ticket: oldTicket)
    #expect(cache.byteCount == data.count + 32)
    cache.configure(bytes: 1 << 20, reserveBytes: 1 << 30, location: reopened)
    cache.put(data, for: second)
    #expect(cache.byteCount == data.count + 32)
    cache.configure(bytes: 1 << 20, reserveBytes: 4 << 20, location: reopened)
    cache.put(data, for: second)
    #expect(cache.get(second, count: data.count) == data)
    let restored = BlockCache(root: cache.root)
    restored.configure(bytes: 1 << 20, location: reopened)
    #expect(restored.get(key, count: data.count) == data)
    #expect(restored.get(second, count: data.count) == data)
    #expect(restored.purge())
    #expect(try Data(contentsOf: untouched) == Data("unchanged".utf8))
    #expect(!fm.fileExists(atPath: cache.root.path))
  }
#endif

func checkVolumeCacheBypass(_ account: Account, path: String, base: URL) async throws {
  let fm = FileManager.default
  let custom = try CacheLocation.Review(base).create()
  let cache = BlockCache(root: base.appendingPathComponent("unselected"))
  cache.configure(bytes: 2 << 20, location: custom)
  let bytes = 1 << 20
  func check(disk: Bool) async throws {
    let storage = try Storage(account, blockKiB: 64, cache: cache)
    let entry = try await storage.stat(path)
    try #require(entry.versioned)
    let data = try await storage.read(path, entry: entry, at: 0, count: bytes)
    let stats = await storage.statistics()
    #expect(data.count == bytes)
    #expect(stats.diskHits == (disk ? 1 : 0))
    #expect(stats.bytes == (disk ? 0 : Int64(bytes)))
    try #require(
      data.enumerated().allSatisfy { $0.element == UInt8(truncatingIfNeeded: $0.offset) })
  }
  try await check(disk: false)
  try await check(disk: true)
  let removed = base.appendingPathComponent("original")
  try fm.moveItem(at: custom.directory, to: removed)
  try await check(disk: false)
  try fm.copyItem(at: removed, to: custom.directory)
  cache.reconsiderVolume()
  try await check(disk: false)
  #expect(!cache.purge())
  #expect(try fm.contentsOfDirectory(atPath: custom.directory.path).count == 1)
  try fm.removeItem(at: custom.directory)
  try fm.moveItem(at: removed, to: custom.directory)
  cache.reconsiderVolume()
  try await check(disk: true)
  #expect(!fm.fileExists(atPath: cache.root.path))
  print(
    "PASS live reads bypass missing and substituted cache then reuse original", account.profile.kind
  )
}
