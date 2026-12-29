#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  /// A server that accepts a request and then never sends a byte. A new
  /// Finder lookup must be able to proceed before we release the response.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_VERSION_RETIRE"] == "1"))
  func retireVersionReads() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(fileURLWithPath: try #require(env["MOUNTLY_READER_BARRIER"]))
    var profile = Profile()
    profile.kind = .s3
    profile.bucket = "mountly-delay"
    profile.name = "History"
    profile.user = "fixture"
    profile.host = "127.0.0.1"
    profile.allowPlain = true
    profile.port = try #require(Int(env["MOUNTLY_INTERRUPTED_PORT"] ?? ""))
    let client = try Storage(Account(profile, secret: "test-only"))
    let fm = FileManager.default
    func revision(_ name: String) -> S3Revision {
      let entry = Entry(name: name, size: (12 << 20) + 17, etag: "\"snapshot\"")
      return S3Revision(
        id: "v1", path: name, deleted: false, latest: false, entry: entry,
        target: profile.recoveryTarget(name))
    }
    let live = revision("history")
    for mode in ["head", "main", "cancel", "task", "lane"] {
      let name = "retire-" + mode
      let item = revision(name)
      let arrived = root.appending(path: name + ".started")
      let release = root.appending(path: name)
      let dest = root.appending(path: name + ".bin")
      let control = DownloadControl()
      let token = client.sessionGeneration
      let read = VersionRead(item, on: client, generation: token, control: control)
      let lane = mode == "lane" ? try await client.acquireVersionLane() : nil
      if mode == "lane" { try #require(lane != nil) }
      defer {
        if !fm.fileExists(atPath: release.path) { try? Data().write(to: release) }
      }
      let before = await client.statistics()
      let completed = Mutex(0)
      let transfer = Task {
        defer { completed.withLock { $0 += 1 } }
        if let lane {
          _ = try await client.extraRange(read, offset: 0, lane: lane)
        } else {
          try await client.download(
            name, to: dest, control: control, version: item
          ) { _, _ in }
        }
      }
      let limit = ContinuousClock.now.advanced(by: .seconds(10))
      while !fm.fileExists(atPath: arrived.path) {
        try #require(ContinuousClock.now < limit)
        try await Task.sleep(for: .milliseconds(10))
      }
      let queued: Task<Void, Error>?
      if let lane {
        let enqueued = Mutex(false)
        queued = Task {
          defer { completed.withLock { $0 += 1 } }
          try await Storage.$readEnqueued.withValue({ enqueued.withLock { $0 = true } }) {
            _ = try await client.extraRange(read, offset: 1 << 20, lane: lane)
          }
        }
        while !enqueued.withLock({ $0 }) {
          try #require(ContinuousClock.now < limit)
          try await Task.sleep(for: .milliseconds(5))
        }
      } else {
        queued = nil
      }
      let begin = ContinuousClock.now
      switch mode {
      case "task": transfer.cancel()
      case "cancel": control.cancel()
      default: client.resetSession()
      }
      let fresh = Task {
        defer { completed.withLock { $0 += 1 } }
        let current = VersionRead(
          live, on: client, generation: client.sessionGeneration, control: DownloadControl())
        return try await client.versionData(current, offset: 0, count: 4096)
      }
      let total = queued == nil ? 2 : 3
      while completed.withLock({ $0 < total }), begin.duration(to: .now) < .seconds(4) {
        try await Task.sleep(for: .milliseconds(10))
      }
      let settled = completed.withLock { $0 }
      print("RETIRED", mode, settled, "/", total, begin.duration(to: .now))
      #expect(settled == total)
      try Data().write(to: release)
      if mode == "task" || mode == "cancel" {
        await #expect(throws: CancellationError.self) { try await transfer.value }
      } else {
        await #expect(throws: Failure.self) { try await transfer.value }
      }
      if let queued {
        await #expect(throws: Failure.self) { try await queued.value }
      }
      #expect(try await fresh.value == Data(repeating: 0, count: 4096))
      let wire = try String(contentsOf: root.appending(path: name + ".wire"), encoding: .utf8)
      let first = mode == "lane" ? "" : "HEAD -\n"
      let expected = mode == "head" ? first : first + "GET bytes=0-1048575\n"
      #expect(wire == expected)
      #expect(!fm.fileExists(atPath: dest.path))
      let files = try fm.contentsOfDirectory(atPath: root.path)
      #expect(!files.contains { $0.hasSuffix(".partial") })
      let stats = await client.statistics()
      #expect(!stats.streaming && stats.volumeBytes == 0)
      #expect(stats.requests - before.requests == 1 + expected.split(separator: "\n").count)
      #expect(stats.bytes - before.bytes == 4096)
    }
    let repetitions = Int(env["MOUNTLY_VERSION_RACES"] ?? "") ?? 6
    try #require(repetitions > 0)
    let lane = try #require(try await client.acquireVersionLane())
    var slowest = Duration.zero
    for round in 0..<repetitions {
      let item = revision("retire-pair-\(round)")
      let control = DownloadControl()
      let read = VersionRead(
        item, on: client, generation: client.sessionGeneration, control: control)
      let before = await client.statistics()
      let completed = Mutex(0)
      let size = VersionWindow.block
      let names = [item.path + "-0", item.path + "-\(size)"]
      defer {
        for name in names { try? Data().write(to: root.appending(path: name)) }
      }
      let first = Task {
        defer { completed.withLock { $0 += 1 } }
        return try await client.versionData(read, offset: 0, count: size)
      }
      let second = Task {
        defer { completed.withLock { $0 += 1 } }
        return try await client.extraRange(read, offset: Int64(size), lane: lane)
      }
      let limit = ContinuousClock.now.advanced(by: .seconds(10))
      for name in names {
        while !fm.fileExists(atPath: root.appending(path: name + ".started").path) {
          try #require(ContinuousClock.now < limit)
          try await Task.sleep(for: .milliseconds(2))
        }
      }
      #expect(control.versionWaiters.count == 2 && client.versionWaiters.count == 2)
      let begin = ContinuousClock.now
      switch round % 3 {
      case 0: control.cancel()
      case 1: client.resetSession()
      default:
        // Several racing requests may arrive while the old handles are
        // being detached on their own queues.
        await withTaskGroup(of: Void.self) { group in
          for _ in 0..<4 {
            group.addTask { control.cancel() }
            group.addTask { client.resetSession() }
          }
        }
      }
      while completed.withLock({ $0 < 2 }), begin.duration(to: .now) < .seconds(4) {
        try await Task.sleep(for: .milliseconds(1))
      }
      slowest = max(slowest, begin.duration(to: .now))
      try #require(completed.withLock { $0 == 2 })
      for task in [first, second] {
        do {
          _ = try await task.value
          Issue.record("Read completed on a retired connection")
        } catch is CancellationError { #expect(round % 3 != 1) } catch let failure as Failure {
          #expect(round % 3 != 0 && failure.status == 502)
        }
      }
      #expect(control.versionWaiters.count == 0 && client.versionWaiters.count == 0)
      let after = await client.statistics()
      #expect(after.requests == before.requests + 2 && after.bytes == before.bytes)
      #expect(!after.streaming)
      control.cancel()
    }
    print("PASS retired both historical reads", repetitions, "pairs, slowest", slowest)
  }
#endif
