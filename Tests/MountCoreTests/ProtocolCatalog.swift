import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CATALOG_KIND"] != nil))
func protocolCatalog() async throws {
  let env = ProcessInfo.processInfo.environment
  var p = Profile()
  p.name = "Catalog " + String(p.id.uuidString.prefix(6))
  p.kind = try #require(env["MOUNTLY_CATALOG_KIND"].flatMap(Provider.init(rawValue:)))
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_CATALOG_PORT"].flatMap(Int.init))
  p.allowPlain = true
  p.user = "fixture"
  if p.kind == .sftp { p.known = try #require(env["MOUNTLY_TEST_HOSTS"]) }
  p.hideLocalDisk = true
  let count = try #require(env["MOUNTLY_CATALOG_COUNT"].flatMap(Int.init))
  let storage = try Storage(Account(p, secret: "test-only"), idleSeconds: 45)
  func peak() -> Int {
    var usage = rusage()
    return getrusage(RUSAGE_SELF, &usage) == 0 ? Int(usage.ru_maxrss) : -1
  }
  let base = peak()
  let begin = ContinuousClock.now
  if env["MOUNTLY_CATALOG_SHORT"] == "1" {
    await #expect(throws: Failure.self) { _ = try await storage.imageEntries("", remaining: 4096) }
    #expect(await storage.statistics().entries == 0)
    print(
      "PASS catalog short \(p.kind) peak=\(peak()) baseline=\(base) refused=\(begin.duration(to: .now))"
    )
    return
  }
  let listing = try await storage.list("")
  let listed = ContinuousClock.now
  try #require(listing.count == count)
  #expect(listing.first?.name == "file-000000.txt")
  let last = String(format: "file-%06d.txt", count - 1)
  #expect(listing.last?.name == last)
  let found = try await storage.stat(last)
  #expect(found.size == 65536 && !found.directory)
  let listPeak = peak()
  if let raw = env["MOUNTLY_CATALOG_FIRST"] {
    let start = try #require(Int64(raw))
    for (index, item) in listing.enumerated() {
      let expected = Date(timeIntervalSince1970: Double(start + Int64(index) * 60))
      if item.modified != expected {
        Issue.record("Catalog date at \(index) was \(item.modified), expected \(expected)")
        break
      }
    }
    print("Catalog times checked", p.kind.rawValue, count)
  }
  let expected = Data(repeating: 88, count: 65536)
  #expect(try await storage.read(last, entry: found, at: 0, count: 65536) == expected)
  print(
    "PASS catalog \(p.kind) items=\(count) baseline=\(base) peak=\(listPeak) list=\(begin.duration(to: listed)) open=\(listed.duration(to: .now))"
  )
  if env["MOUNTLY_CATALOG_MOUNT"] == "1" {
    let start = ContinuousClock.now
    let probe = CatalogProbe()
    probe.capture(storage)
    let bridge = try await Bridge.local(storage)
    defer { bridge.stop() }
    let before = await storage.statistics()
    let disk = try await Mount.attach(bridge)
    let mounted = ContinuousClock.now
    let fm = FileManager.default
    var copied = false
    let destination = fm.temporaryDirectory.appending(path: UUID().uuidString)
    do {
      let path = try await bridge.finderPath(last)
      let file = disk.appending(path: path)
      let enumerated = try probe.check(
        file.deletingLastPathComponent(), items: listing,
        trial: env["MOUNTLY_CATALOG_TRIAL"].flatMap(Int.init) ?? 1)
      let listed = await storage.statistics()
      #expect(listed.requests == before.requests && listed.bytes == before.bytes)
      let copy = ContinuousClock.now
      try fm.copyItem(at: file, to: destination)
      copied = true
      print(
        "Catalog disk \(p.kind) warm mount=\(start.duration(to: mounted)) directory=\(mounted.duration(to: enumerated)) copy=\(copy.duration(to: .now)) peak=\(peak())"
      )
    } catch {
      let after = await storage.statistics()
      let failure = storage.readActivity.interruption
      print(
        "Catalog error server requests=\(after.requests - before.requests) bytes=\(after.bytes - before.bytes) source=\(String(describing: failure?.cause))"
      )
      Issue.record(error)
    }
    if let stats = bridge.imageConnections?.statistics {
      print(
        "Image sessions \(p.kind) opened=\(stats.accepted) requests=\(stats.requests) eligible=\(stats.eligible) peak=\(stats.peak) failed=\(stats.failed) status=\(stats.lastStatus ?? 0)"
      )
    }
    try await Mount.ejectImage(disk, owner: bridge)
    rmdir(disk.path)
    defer { try? fm.removeItem(at: destination) }
    if copied { #expect(try Data(contentsOf: destination) == expected) }
  }
}
