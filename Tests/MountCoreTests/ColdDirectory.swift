import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG || MOUNTLY_BENCH
  extension CatalogProbe {
    func list(_ folder: URL, items: [Entry], via source: String, trial: Int) throws {
      let count = items.count
      switch source {
      case "Foundation": try check(folder, items: items, trial: trial)
      case "readdir":
        var state = stat()
        guard lstat(folder.path, &state) == 0 else { throw CheckedDirectory.incomplete }
        try CheckedDirectory.confirm(folder, device: state.st_dev, count: count) {
          items[$0].name
        }
      case "bulk":
        var state = stat()
        guard lstat(folder.path, &state) == 0 else { throw CheckedDirectory.incomplete }
        var seen = 0
        let loaded = try CheckedDirectory.withDirectory(folder, initial: state) { fd in
          try DirectoryBatch.edit.read(fd) { row in
            guard seen < count, row.name == items[seen].name, row.device == state.st_dev,
              row.type == VREG.rawValue, row.bytes == items[seen].size
            else { throw Failure("Unexpected \(row.name) at \(seen)") }
            seen += 1
          }
        }
        guard loaded && seen == count else { throw Failure("Partial \(seen)") }
      default: throw Failure("Bad API")
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COLD_FOLDER"] != nil))
  func coldLocalDirectory() async throws {
    let env = ProcessInfo.processInfo.environment
    let count = try #require(env["MOUNTLY_COLD_FOLDER"].flatMap(Int.init))
    let waits = (env["MOUNTLY_COLD_WAITS"] ?? "0").split(separator: ",").compactMap { Int($0) }
    try #require((16...200000).contains(count) && (1...60).contains(waits.count))
    let readers = try #require(Int(env["MOUNTLY_COLD_READERS"] ?? "1"))
    try #require((1...8).contains(readers))
    let repeats = try #require(Int(env["MOUNTLY_COLD_REPEATS"] ?? "1"))
    try #require((1...100).contains(repeats))
    let api = env["MOUNTLY_COLD_API"] ?? "Foundation"
    try #require(["mixed", "bulk", "Foundation", "readdir"].contains(api))
    let items = (0..<count).map { Entry(name: String(format: "file-%06d.txt", $0), size: 65536) }
    let image = try LocalImage.directoryTestImage(items, child: env["MOUNTLY_COLD_NESTED"] == "1")
    if count >= 1024 { try #require(image.isHFS) }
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
        let initial = bridge.imageConnections?.statistics.requests ?? -1
        for round in 0..<repeats {
          let base = (trial * repeats + round) * readers
          let check: @Sendable (Int) -> Void = { reader in
            let source = api == "mixed" ? ["Foundation", "readdir", "bulk"][reader % 3] : api
            let label = "\(source) trial=\(trial+1) round=\(round+1) reader=\(reader+1)"
            do {
              try probe.list(folder, items: items, via: source, trial: base + reader + 1)
            } catch {
              print("COLD-FAILED", label, error)
              Issue.record(error, "\(label)")
            }
          }
          if readers == 1 {
            check(0)
          } else {
            await withTaskGroup(of: Void.self) { group in
              for reader in 0..<readers {
                group.addTask { check(reader) }
              }
            }
          }
        }
        let finish = ContinuousClock.now
        let stats = try #require(bridge.imageConnections?.statistics)
        print(
          "COLD trial=\(trial+1) pause_us=\(delay) setup=\(attach.duration(to:start)) duration=\(start.duration(to:finish)) bridge=\(stats.requests) failed=\(stats.failed) peak=\(stats.peak) readers=\(readers) extra=\(stats.requests - initial)"
        )
        #expect(stats.failed == 0)
        let report = await storage.statistics()
        #expect(report.bytes == 0 && report.requests == 0)
      } catch { Issue.record(error) }
      try await Mount.ejectImage(point, owner: bridge)
      rmdir(point.path)
    }
  }
#endif
