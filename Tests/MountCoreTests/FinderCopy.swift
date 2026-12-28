import Foundation
import Testing

@testable import MountCore

// Interactive, opt-in fixture. The app does not read or write the global
// pasteboard. Only this test process samples per-volume counters.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_FINDER_DIRECTORY"] != nil))
func finderCopyTrial() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) } ?? []
  try #require(ports.count == 5)
  let root = URL(fileURLWithPath: try #require(env["MOUNTLY_FINDER_DIRECTORY"]), isDirectory: true)
  let tag = String(UUID().uuidString.prefix(6))
  let fm = FileManager.default
  let marker = root.appendingPathComponent("events")
  let modes = env["MOUNTLY_FINDER_LAB"] == "network" ? ["Network"] : ["Local", "Edit", "Network"]
  var mounted = [(String, Bridge, URL)]()
  let start = ContinuousClock.now
  func record(_ value: String) throws {
    let line = "\(start.duration(to: .now)) \(value)\n"
    let output = try FileHandle(forWritingTo: marker)
    defer { try? output.close() }
    try output.seekToEnd()
    try output.write(contentsOf: Data(line.utf8))
    print(line, terminator: "")
    fflush(nil)
  }
  try Data().write(to: marker, options: .withoutOverwriting)
  do {
    for mode in modes {
      var p = Profile()
      p.name = "Probe-" + tag + "-" + mode
      p.kind = .s3
      p.port = ports[3]
      p.host = "127.0.0.1"
      p.user = "fixture"
      p.allowPlain = true
      p.bucket = "mountly-test"
      p.root = "probe/" + mode
      p.readOnly = mode != "Edit"
      p.localEdits = mode == "Edit"
      p.localDisk = mode != "Network"
      let cache = BlockCache(root: root.appendingPathComponent("cache-" + mode))
      cache.configure(bytes: 16 << 20)
      let storage = try Storage(Account(p, secret: "test-only"), cache: cache)
      let bridge: Bridge
      if mode == "Edit" {
        bridge = try await Bridge.editing(
          storage, base: root.appendingPathComponent("disks"),
          journals: root.appendingPathComponent("journal"))
      } else if mode == "Local" {
        bridge = try await Bridge.local(storage)
      } else {
        bridge = try Bridge(storage)
      }
      let point = try await Mount.attach(bridge)
      mounted.append((mode, bridge, point))
      try record("SOURCE " + point.appendingPathComponent(mode + ".bin").path)
    }
    try record("DESTINATIONS " + root.path + "/{Cold,Warm}")
    let deadline = ContinuousClock.now.advanced(by: .seconds(600))
    var last = [String: String]()
    var finished = Set<String>()
    var completeAt: ContinuousClock.Instant?
    while !fm.fileExists(atPath: root.appendingPathComponent("finish").path) {
      try Task.checkCancellation()
      for (mode, bridge, _) in mounted {
        let stats = await bridge.storage.statistics()
        let values =
          "requests \(stats.requests) bytes \(stats.bytes) hits \(stats.diskHits) memory \(stats.cachedBytes) peak \(stats.peakBytes) ssd \(stats.ssdBytes)"
        if last[mode] != values {
          try record(mode + " " + values)
          last[mode] = values
        }
        for batch in ["Cold", "Warm"] {
          let name = batch + "/" + mode + ".bin"
          guard !finished.contains(name) else { continue }
          let file = root.appendingPathComponent(name)
          if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == 4 << 20
          {
            try record("DESTINATION " + name)
            finished.insert(name)
          }
        }
      }
      if finished.count == modes.count * 2 {
        if let completeAt {
          if completeAt.duration(to: .now) >= .seconds(15) { break }
        } else {
          completeAt = .now
        }
      }
      if ContinuousClock.now >= deadline { break }
      try await Task.sleep(for: .milliseconds(150))
    }
    #expect(finished.count == modes.count * 2)
  } catch { Issue.record(error) }
  for (mode, bridge, point) in mounted.reversed() {
    do {
      if bridge.isLocal {
        try await Mount.ejectImage(point)
        try await bridge.edits?.sealAfterEjection(point)
      } else {
        try await Mount.detach(point)
      }
      bridge.stop()
      rmdir(point.path)
      try record("EJECT " + mode)
    } catch { Issue.record(error) }
  }
}
