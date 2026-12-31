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
  try #require(idle.requests == 1 && !idle.connected && storage.nativeRootProbeAbsent("._."))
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
  #expect(!storage.nativeRootProbeAbsent("._."))
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 207)
  try FileManager.default.removeItem(at: marker)
  storage.refresh()
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 404)
  #expect(storage.nativeRootProbeAbsent("._."))
  try Data().write(to: marker, options: .withoutOverwriting)
  var conditional = fields
  conditional["If-Match"] = "\"v1\""
  let current = try await volume.call("PROPFIND", "._.", conditional)
  #expect(current.status == 207)
  #expect(!storage.nativeRootProbeAbsent("._."))
  let present = try await volume.call("PROPFIND", "._.", fields)
  #expect(present.status == 207)
  let bytes = try await volume.call("GET", "._.", ["User-Agent": agent])
  #expect(bytes.status == 200 && bytes.data == Data("existing".utf8))
  try FileManager.default.removeItem(at: marker)
  storage.refresh()
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 404)
  #expect(storage.nativeRootProbeAbsent("._."))
  storage.resetSession()
  #expect(!storage.nativeRootProbeAbsent("._."))
  try Data().write(to: marker, options: .withoutOverwriting)
  #expect(try await volume.call("PROPFIND", "._.", fields).status == 207)
  print(
    "PASS 32 idle root probes with no connection, listing, conditional recheck, actual bytes and reset"
  )
}

@Test func nativeRootProbeHintsHaveOneOriginalExpiry() throws {
  let cache = DirectoryCache()
  let ttl = Duration.seconds(15)
  let icon = ".VolumeIcon.icns"
  #expect(!cache.rootProbeAbsent(icon, ttl: ttl))
  _ = cache.insert([], for: "Studio")
  #expect(!cache.rootProbeAbsent(icon, ttl: ttl))
  _ = cache.insert([Entry(name: ".DS_Store")], for: "")
  let at = try #require(cache[""]?.date)
  cache.willClear()
  #expect(!cache.rootProbeAbsent(icon, ttl: ttl))
  cache.removeAll(scheduled: true, preserveRootProbes: true)
  #expect(cache.totals.entries == 0)
  #expect(cache.rootProbeAbsent(icon, ttl: ttl, now: at + .seconds(14)))
  #expect(!cache.rootProbeAbsent(".DS_Store", ttl: ttl))
  #expect(!cache.rootProbeAbsent("Studio/" + icon, ttl: ttl))
  #expect(!cache.rootProbeAbsent(".secret", ttl: ttl))
  cache.removeAll(idle: true)
  #expect(!cache.rootProbeAbsent(icon, ttl: ttl, now: at + ttl))
  _ = cache.insert([Entry(name: icon)], for: "")
  #expect(!cache.rootProbeAbsent(icon, ttl: ttl))
  #expect(cache.rootProbeAbsent(".DS_Store", ttl: ttl))
  cache.willClear()
  cache.willClear()
  cache.removeAll(scheduled: true)
  cache.removeAll(scheduled: true, preserveRootProbes: true)
  #expect(!cache.rootProbeAbsent(".DS_Store", ttl: ttl))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func nativeRootProbeAfterNestedBatchOnlyAnswersUnconditionalMetadata() async throws {
  let env = ProcessInfo.processInfo.environment
  let marker = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"])).appending(
    path: "volume-icon")
  var p = Profile()
  p.kind = .dav
  p.name = "Native icon"
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  p.root = "probe-icons"
  p.ttl = 120
  let storage = try Storage(Account(p))
  let volume = try await NetworkVolume(storage)
  defer { volume.stop() }
  let agent = "WebDAVFS/3.0.0"
  let fields = ["User-Agent": agent, "Depth": "0"]
  let icon = ".VolumeIcon.icns"
  let names = [
    icon, ".DS_Store", ".Spotlight-V100", ".metadata_never_index_unless_rootfs",
    ".metadata_never_index", ".metadata_direct_scope_only",
  ]
  func nested() async throws {
    storage.refresh()
    let initial = try await volume.call("PROPFIND", icon, fields)
    try #require(initial.status == 404)
    storage.refreshAfterBatch(in: "nested")
    let idle = await storage.statistics()
    try #require(idle.entries == 0)
    try #require(storage.nativeRootProbeAbsent(icon))
  }

  try await nested()
  let before = await storage.statistics()
  for name in names {
    let probe = try await volume.call("PROPFIND", name, fields)
    #expect(probe.status == 404 && probe["Cache-Control"] == "no-store")
  }
  let after = await storage.statistics()
  #expect(after.requests == before.requests && after.entries == 0)
  try Data().write(to: marker, options: .withoutOverwriting)
  defer { try? FileManager.default.removeItem(at: marker) }
  var conditional = fields
  conditional["If-Match"] = "\"v1\""
  #expect(try await volume.call("PROPFIND", icon, conditional).status == 207)
  #expect(!storage.nativeRootProbeAbsent(icon))
  #expect(try await volume.call("PROPFIND", icon, fields).status == 207)
  for mode in ["refresh", "root", "reset", "client", "depth", "read"] {
    try FileManager.default.removeItem(at: marker)
    try await nested()
    try Data().write(to: marker, options: .withoutOverwriting)
    var headers = fields
    switch mode {
    case "refresh": storage.refresh()
    case "root": storage.refreshAfterBatch(in: "")
    case "reset": storage.resetSession()
    case "client": headers["User-Agent"] = "other"
    case "depth": headers["Depth"] = "1"
    default:
      let read = try await volume.call("GET", icon, ["User-Agent": agent])
      #expect(read.status == 200 && read.data == Data("existing".utf8))
      continue
    }
    let result = try await volume.call("PROPFIND", icon, headers)
    #expect(result.status == 207, "\(mode)")
    #expect(!storage.nativeRootProbeAbsent(icon))
  }
  print(
    "PASS delayed native probes after nested batch, current icon after refresh, root changes, conditions and reads"
  )
}
