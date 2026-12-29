import Foundation
import Testing

@testable import MountCore

#if DEBUG
  // The busy callback must arrive before the blocked transport is
  // released. Let the caller exercise either completion or cancellation.
  func inspectBusyVolume(_ storage: Storage) async throws -> Task<Storage.Statistics, Error> {
    let before = storage.transportHealth
    let start = ContinuousClock.now
    let (frames, changes) = AsyncStream<VolumeHealth>.makeStream()
    let result = Task {
      defer { changes.finish() }
      return try await storage.displayStatistics { changes.yield($0) }
    }
    var iterator = frames.makeAsyncIterator()
    let sample = await iterator.next()
    #expect(sample == before)
    #expect(storage.transportHealth.requests == before.requests)
    print("BUSY_ACTIVITY", storage.profile.kind.rawValue, start.duration(to: .now))
    return result
  }

  // A GET started after a full listing has populated the metadata cache.
  // Check whether the volume sends these metadata-only requests to the
  // blocked queue. If it does, cancel immediately instead of using a timer.
  private func checkWarmFolder(_ storage: Storage, file: Entry) async throws {
    let before = storage.transportHealth.requests
    let start = ContinuousClock.now
    let (waiting, queued) = AsyncStream<Void>.makeStream()
    let work = Task {
      defer { queued.finish() }
      try await Storage.$readEnqueued.withValue({ queued.yield() }) {
        let page = try await storage.search("", query: "small")
        #expect(page.entries.map(\.name).sorted() == ["group-small", "small"])
        let other = try await storage.stat("small", browsing: true)
        #expect(other.size == 4096)
        let same = try await storage.stat(file.name, browsing: true)
        #expect(same.matchesExactly(file))
        let shown = try await storage.visiblePath(file.name, pages: FolderPages())
        #expect(shown == file.name)
        for absent in ["._.", "unknown.txt"] {
          do {
            _ = try await storage.stat(absent, browsing: true)
            Issue.record("Absent file reported as present")
          } catch let error as Failure {
            #expect(error.status == 404)
          }
        }
      }
    }
    for await _ in waiting {
      work.cancel()
      _ = try? await work.value
      Issue.record("Cached folder had to wait for an unrelated download")
      return
    }
    try await work.value
    #expect(storage.transportHealth.requests == before)
    print("CACHED_FOLDER", file.name, start.duration(to: .now))
  }

  private func inspectMountedFolder(_ storage: Storage, file: Entry) async throws {
    let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bridge = try Bridge(storage)
    defer { bridge.stop() }
    defer { rmdir(base.path) }
    let requested = ContinuousClock.now
    let point = try await Mount.attach(bridge, base: base)
    defer { rmdir(point.path) }
    let mounted = ContinuousClock.now
    do {
      let size = try await withCheckedThrowingContinuation {
        (c: CheckedContinuation<Int?, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
          c.resume(
            with: Result {
              let names = try FileManager.default.contentsOfDirectory(atPath: point.path)
              guard names.contains("small"), names.contains(file.name) else {
                throw Failure("Missing file")
              }
              return try point.appendingPathComponent("small").resourceValues(forKeys: [
                .fileSizeKey
              ]).fileSize
            })
        }
      }
      #expect(size == 4096)
      print(
        "CACHED_MOUNT", "attach", requested.duration(to: mounted), "list",
        mounted.duration(to: .now))
    } catch {
      try await Mount.detach(point)
      throw error
    }
    try await Mount.detach(point)
  }

  /// Hold a real WebDAV GET and queue searches as well as listings that
  /// require the original volume queue. No canceled request may reach the
  /// transport, even after the server lets the active reader finish.
  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"] != nil),
    arguments: [false, true])
  func dropQueuedPanelReads(reset: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
    var profile = Profile()
    profile.kind = .dav
    profile.name = "Mountly-Test-" + UUID().uuidString.prefix(7)
    profile.host = "127.0.0.1"
    profile.port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
    profile.readOnly = true
    profile.allowPlain = true
    let storage = try Storage(Account(profile), blockKiB: 64)
    let folder = URL(
      fileURLWithPath: try #require(env["MOUNTLY_READER_BARRIER"]), isDirectory: true)
    let name = reset ? "group-panel-reset" : "group-panel-cancel"
    let stall = folder.appendingPathComponent(name + ".started")
    let release = folder.appendingPathComponent(name)
    defer { try? Data().write(to: release, options: .withoutOverwriting) }
    let file = try await storage.stat(name)
    let before = storage.transportHealth.requests
    let active = Task {
      try await storage.read(name, entry: file, at: 0, count: 4096, browsing: true)
    }
    for _ in 0..<800 {
      if FileManager.default.fileExists(atPath: stall.path) { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(FileManager.default.fileExists(atPath: stall.path))
    try await checkWarmFolder(storage, file: file)
    if !reset, env["MOUNTLY_PANEL_MOUNT"] == "1" {
      try await inspectMountedFolder(storage, file: file)
      #expect(storage.transportHealth.requests == before)
    }
    storage.refresh()
    let activity = try await inspectBusyVolume(storage)
    let start = ContinuousClock.now
    var suspendedSearch: Task<Void, Error>?
    for i in 0..<64 {
      let (parked, signal) = AsyncStream<Void>.makeStream()
      let waiting = Task {
        defer { signal.finish() }
        try await Storage.$readEnqueued.withValue({ signal.yield() }) {
          switch i % 8 {
          case 1: _ = try await storage.stat("small")
          case 3: _ = try await storage.browse("")
          case 5: _ = try await storage.snapshot("")
          case 7: _ = try await storage.list("")
          default: _ = try await storage.search("", query: "small")
          }
        }
      }
      var queued = false
      for await _ in parked {
        queued = true
        break
      }
      try #require(queued, "Request \(i) stayed on the stalled transport queue")
      if reset && i == 62 {
        suspendedSearch = waiting
        continue
      }
      if reset && i == 63 {
        storage.resetSession()
        for request in [try #require(suspendedSearch), waiting] {
          do {
            try await request.value
            Issue.record("The queued request outlived its session")
          } catch let failure as Failure {
            #expect(failure.status == 502)
          }
        }
      } else {
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
      }
    }
    let time = start.duration(to: .now)
    #expect(storage.transportHealth.requests == before)
    if reset {
      activity.cancel()
      await #expect(throws: CancellationError.self) { try await activity.value }
    }
    try Data().write(to: release, options: .withoutOverwriting)
    if reset {
      await #expect(throws: Failure.self) { try await active.value }
    } else {
      let bytes = try await active.value
      #expect(bytes == Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) }))
    }
    let stats = await storage.statistics()
    if !reset {
      let full = try await activity.value
      #expect(full.requests == stats.requests && full.bytes == stats.bytes)
    }
    #expect(stats.requests == before + 1)
    #expect(storage.transportHealth.requests == before + 1)
    let fresh = try await storage.search("", query: "small")
    #expect(fresh.entries.contains { $0.name == "small" })
    #expect(storage.transportHealth.requests == before + 2)
    print("PANEL_QUEUE", name, time, "discarded=64", "late=0")
  }
#endif
