import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG || MOUNTLY_BENCH
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COLD_FOLDER"] != nil))
  func coldLocalDirectory() async throws {
    let env = ProcessInfo.processInfo.environment
    let count = try #require(env["MOUNTLY_COLD_FOLDER"].flatMap(Int.init))
    let waits = (env["MOUNTLY_COLD_WAITS"] ?? "0").split(separator: ",").compactMap { Int($0) }
    try #require((3000...200000).contains(count) && (1...60).contains(waits.count))
    let items = (0..<count).map { Entry(name: String(format: "file-%06d.txt", $0), size: 65536) }
    let image = try LocalImage.directoryTestImage(items)
    for (trial, delay) in waits.enumerated() {
      try #require((0...30000).contains(delay))
      var p = Profile()
      p.kind = .demo
      p.name = "Cold-" + String(p.id.uuidString.prefix(8))
      p.localDisk = true
      p.hideLocalDisk = true
      let storage = try Storage(Account(p))
      let bridge = try Bridge(storage, image: image)
      defer { bridge.stop() }
      let probe = CatalogProbe()
      storage.readActivity.observeRequests { range in
        probe.ranges.withLock { if $0.count < 8192 { $0.append(range) } }
        if delay > 0 { usleep(useconds_t(delay)) }
      }
      let attach = ContinuousClock.now
      let point = try await Mount.attach(bridge)
      let folder = point.appending(path: image.container ?? "")
      do {
        let start = ContinuousClock.now
        try probe.check(folder, items: items, trial: trial + 1)
        let finish = ContinuousClock.now
        let stats = try #require(bridge.imageConnections?.statistics)
        print(
          "COLD trial=\(trial+1) pause_us=\(delay) setup=\(attach.duration(to:start)) duration=\(start.duration(to:finish)) bridge=\(stats.requests) failed=\(stats.failed) peak=\(stats.peak)"
        )
        #expect(stats.failed == 0)
        let report = await storage.statistics()
        #expect(report.bytes == 0 && report.requests == 0)
      } catch { Issue.record(error) }
      try await Mount.ejectImage(point)
      rmdir(point.path)
    }
  }
#endif
