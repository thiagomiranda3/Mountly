import Foundation
import Testing

@testable import MountCore

@Test func nativeRootSidecarHintLivesOnlyForTheDisplayedRoot() {
  let cache = DirectoryCache()
  #expect(!cache.rootSidecarAbsent)
  _ = cache.insert([], for: "nested")
  #expect(!cache.rootSidecarAbsent)
  _ = cache.insert([Entry(name: "ordinary")], for: "")
  #expect(cache.rootSidecarAbsent)
  cache.removeAll(idle: true)
  #expect(cache.totals.entries == 0)
  #expect(cache.rootSidecarAbsent)
  _ = cache.insert([Entry(name: "._.")], for: "")
  #expect(!cache.rootSidecarAbsent)
  _ = cache.insert([], for: "")
  cache.willClear()
  #expect(!cache.rootSidecarAbsent)
  _ = cache.insert([], for: "")
  cache.removeAll(idle: true)
  #expect(!cache.rootSidecarAbsent)
  cache.removeAll(scheduled: true)
  #expect(!cache.rootSidecarAbsent)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func nativeRootSidecarProbesStayLocalAndRespectARealFile() async throws {
  let env = ProcessInfo.processInfo.environment
  let marker = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"])).appending(
    path: "root-sidecar")
  var p = Profile()
  p.kind = .dav
  p.name = "Native root"
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  p.root = "probe-root"
  let storage = try Storage(Account(p), idleSeconds: 1)
  let volume = try await NetworkVolume(storage)
  defer { volume.stop() }
  let agent = "WebDAVFS/3.0.0"
  let fields = ["User-Agent": agent, "Depth": "0"]
  let initial = try await volume.call("PROPFIND", "._.", fields)
  #expect(initial.status == 404)
  let limit = ContinuousClock.now + .seconds(8)
  while await storage.statistics().entries != 0 {
    try #require(ContinuousClock.now < limit)
    try await Task.sleep(for: .milliseconds(25))
  }
  let idle = await storage.statistics()
  try #require(idle.requests == 1 && !idle.connected && storage.nativeRootSidecarAbsent)
  for _ in 0..<32 {
    let probe = try await volume.call("PROPFIND", "._.", fields)
    #expect(probe.status == 404 && probe["Cache-Control"] == "no-store")
  }
  let after = await storage.statistics()
  #expect(!after.connected && after.entries == 0 && after.requests == idle.requests)
  try Data().write(to: marker, options: .withoutOverwriting)
  defer { try? FileManager.default.removeItem(at: marker) }
  let listing = try await volume.call("PROPFIND", "", ["User-Agent": agent, "Depth": "1"])
  #expect(listing.status == 207 && String(decoding: listing.data, as: UTF8.self).contains("/._."))
  #expect(!storage.nativeRootSidecarAbsent)
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 207)
  try FileManager.default.removeItem(at: marker)
  storage.refresh()
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 404)
  #expect(storage.nativeRootSidecarAbsent)
  try Data().write(to: marker, options: .withoutOverwriting)
  var conditional = fields
  conditional["If-Match"] = "\"v1\""
  let current = try await volume.call("PROPFIND", "._.", conditional)
  #expect(current.status == 207)
  #expect(!storage.nativeRootSidecarAbsent)
  let present = try await volume.call("PROPFIND", "._.", fields)
  #expect(present.status == 207)
  let bytes = try await volume.call("GET", "._.", ["User-Agent": agent])
  #expect(bytes.status == 200 && bytes.data == Data("existing".utf8))
  try FileManager.default.removeItem(at: marker)
  storage.refresh()
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 404)
  #expect(storage.nativeRootSidecarAbsent)
  storage.resetSession()
  #expect(!storage.nativeRootSidecarAbsent)
  try Data().write(to: marker, options: .withoutOverwriting)
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 207)
  print(
    "PASS 32 idle root probes with no connection, listing, conditional recheck, actual bytes and reset"
  )
}
