import Foundation
import Synchronization
import Testing

@testable import MountCore

final class CatalogProbe: Sendable {
  let ranges = Mutex<[Range<Int64>]>([])
  func capture(_ storage: Storage) {
    #if DEBUG || MOUNTLY_BENCH
      storage.readActivity.observeRequests { [weak self] range in
        self?.ranges.withLock { if $0.count < 8192 { $0.append(range) } }
      }
    #endif
  }
  private func inspect(_ names: [String], _ expected: Set<String>, api: String) -> Bool {
    var missing = expected
    var extras = [String]()
    for name in names {
      if missing.remove(name) == nil { extras.append(name) }
    }
    guard names.count == expected.count && extras.isEmpty && missing.isEmpty else {
      let gaps = missing.sorted()
      print(
        "MISMATCH api=\(api) actual=\(names.count) expected=\(expected.count) extras=\(extras.count) first=\(extras.prefix(5)) missing=\(gaps.count) first=\(gaps.prefix(5)) last=\(gaps.suffix(5))"
      )
      return false
    }
    return true
  }
  func check(_ directory: URL, items: [Entry], trial: Int) throws {
    let fm = FileManager.default
    let expected = Set(items.map(\.name))
    do {
      let names = try fm.contentsOfDirectory(atPath: directory.path)
      if inspect(names, expected, api: "Foundation") { return }
    } catch {
      print("MISMATCH api=Foundation error=\(error)")
    }
    // A second enumeration diagnoses a failure. It cannot turn the trial green.
    let initial = ranges.withLock { $0 }
    var raw = [String]()
    if let stream = opendir(directory.path) {
      defer { closedir(stream) }
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          print("END readdir errno=\(errno)")
          break
        }
        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name != "." && name != ".." { raw.append(name) }
      }
      print("FOLLOWUP readdir valid=\(inspect(raw,expected,api:"readdir"))")
    }
    let second = try fm.contentsOfDirectory(atPath: directory.path)
    print("FOLLOWUP Foundation valid=\(inspect(second,expected,api:"second"))")
    print(
      "PROBE trial=\(trial) rangeCount=\(initial.count) unique=\(Set(initial).count) tail=\(initial.suffix(6)) followup=\(ranges.withLock {$0.count}-initial.count)"
    )
    Issue.record("Unexpected directory result at trial \(trial)")
  }
}

private struct ListingPlan: Decodable {
  let kind: String
  let port: Int
  let faults: [String]
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LIST_LAB"] != nil))
func interruptedCatalogRoundTrip() async throws {
  let env = ProcessInfo.processInfo.environment
  let input = try #require(env["MOUNTLY_LIST_LAB"])
  let plans = try JSONDecoder().decode([ListingPlan].self, from: Data(input.utf8))
  let count = try #require(env["MOUNTLY_LIST_COUNT"].flatMap(Int.init))
  let mount = env["MOUNTLY_LIST_MOUNT"] == "1"
  let repeatMounts = try #require(env["MOUNTLY_LIST_REPEAT"].flatMap(Int.init))
  try #require((1...50).contains(repeatMounts))
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  for plan in plans {
    var p = Profile()
    p.name = "Check-" + String(p.id.uuidString.prefix(6))
    p.kind = try #require(Provider(rawValue: plan.kind))
    p.host = "127.0.0.1"
    p.port = plan.port
    p.allowPlain = true
    p.user = "fixture"
    if p.kind == .sftp { p.known = try #require(env["MOUNTLY_TEST_HOSTS"]) }
    if p.kind == .s3 { p.bucket = "listing-test" }
    p.localDisk = true
    p.hideLocalDisk = true
    let storage = try Storage(Account(p, secret: "test-only"))
    let last = String(format: "file-%06d.txt", count - 1)
    for mode in plan.faults {
      do {
        let items = try await storage.imageEntries("", remaining: 200_000)
        Issue.record(
          "Accepted \(plan.kind) \(mode) rows=\(items.count) last=\(items.last?.name ?? "-")")
      } catch {
        let info = await storage.statistics()
        #expect(info.entries == 0 && info.bytes == 0)
        print("REFUSED \(plan.kind) \(mode) error=\(error.localizedDescription)")
      }
      storage.refresh()
    }
    let start = ContinuousClock.now
    let items = try await storage.list("")
    try #require(
      items.count == count && items.first?.name == "file-000000.txt" && items.last?.name == last)
    for (i, item) in items.enumerated() {
      guard item.name == String(format: "file-%06d.txt", i), item.size == 65536, !item.directory
      else {
        throw Failure("Incorrect \(plan.kind) recovered item \(i)")
      }
    }
    let enumerated = ContinuousClock.now
    let expected = Data((0..<65536).map { UInt8($0 % 251) })
    if p.kind.web {
      // The very first GET claims success for the whole object but
      // advertises just the first part of a larger representation.
      let item = try #require(items.last)
      do {
        _ = try await storage.read(last, entry: item, at: 0, count: expected.count)
        Issue.record("Accepted a partial object as complete")
      } catch let error as Failure {
        #expect(error.status == 502)
        #expect(await storage.statistics().bytes == 0)
        print("REFUSED \(plan.kind) partial-file error=\(error.localizedDescription)")
      }
    }
    if mount {
      for trial in 1...repeatMounts {
        let probe = CatalogProbe()
        probe.capture(storage)
        let bridge = try await Bridge.local(storage)
        defer { bridge.stop() }
        let before = await storage.statistics()
        let point = try await Mount.attach(bridge)
        let target = root.appending(path: "\(plan.kind)-\(trial).copy")
        do {
          let visible = try await bridge.finderPath(last)
          let origin = point.appending(path: visible)
          try probe.check(origin.deletingLastPathComponent(), items: items, trial: trial)
          let listed = await storage.statistics()
          #expect(listed.requests == before.requests && listed.bytes == before.bytes)
          try fm.copyItem(at: origin, to: target)
          let health = try #require(bridge.imageConnections?.statistics)
          #expect(health.failed == 0 && health.lastStatus == nil)
          print("IMAGE \(plan.kind) opens=\(health.accepted) requests=\(health.requests)")
        } catch { Issue.record(error) }
        try await Mount.ejectImage(point)
        rmdir(point.path)
        #expect(try Data(contentsOf: target) == expected)
      }
    } else {
      let leaf = try #require(items.last)
      let actual = try await storage.read(last, entry: leaf, at: 0, count: 65536)
      #expect(actual == expected)
    }
    print(
      "RECOVERED \(plan.kind) faults=\(plan.faults.count) entries=\(count) list=\(start.duration(to:enumerated)) open=\(enumerated.duration(to:.now))"
    )
  }
}
