import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ACCESS_LAB"] == "1"))
func accessProbe() async throws {
  let ports =
    ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap {
      Int($0)
    } ?? []
  try #require(ports.count == fixtureProviders.count)
  let fm = FileManager.default
  let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: folder) }
  let input = folder.appendingPathComponent("input")
  try Demo.pdf.write(to: input)
  for hidden in [false, true] {
    var p = Profile()
    p.kind = .s3
    p.port = ports[3]
    p.name = "Access-" + String(p.id.uuidString.prefix(8))
    p.host = "127.0.0.1"
    p.user = "fixture"
    p.allowPlain = true
    p.readOnly = false
    p.bucket = "mountly-test"
    let writer = try Storage(Account(p, secret: "test-only"))
    let key = p.name + ".pdf"
    try await writer.apply(.put(input, nil), to: p.name + "/" + key)
    p.root = p.name
    p.readOnly = true
    p.localDisk = true
    p.hideLocalDisk = hidden
    let storage = try Storage(Account(p, secret: "test-only"))
    let bridge = try await Bridge.local(storage)
    func sample(_ stage: String, from previous: Storage.Statistics) async -> Storage.Statistics {
      let next = await storage.statistics()
      print(
        "ACCESS", hidden ? "hidden" : "visible", stage, "requests",
        next.requests - previous.requests, "bytes", next.bytes - previous.bytes)
      return next
    }
    let before = await storage.statistics()
    let point = try await Mount.attach(bridge)
    do {
      let url = point.appendingPathComponent(key)
      var flags = statfs()
      try #require(statfs(point.path, &flags) == 0)
      #expect((flags.f_flags & UInt32(MNT_DONTBROWSE) != 0) == hidden)
      let mounted = await sample("attach", from: before)
      try await Task.sleep(for: .seconds(3))
      let idle = await sample("idle", from: mounted)
      let names = try fm.contentsOfDirectory(atPath: point.path)
      #expect(names.contains(key))
      let listed = await sample("list", from: idle)
      do {
        try await Mount.launch("/usr/bin/mdls", ["-name", "kMDItemContentType", url.path])
      } catch { print("ACCESS metadata unavailable") }
      let queried = await sample("mdls", from: listed)
      try await Mount.launch("/usr/bin/qlmanage", ["-t", "-s", "320", "-o", folder.path, url.path])
      #expect(fm.fileExists(atPath: folder.appendingPathComponent(key + ".png").path))
      let preview = await sample("quicklook", from: queried)
      #expect(try Data(contentsOf: url) == Demo.pdf)
      _ = await sample("open", from: preview)
    } catch { Issue.record(error) }
    try await Mount.ejectImage(point, owner: bridge)
    bridge.stop()
    rmdir(point.path)
  }
}
