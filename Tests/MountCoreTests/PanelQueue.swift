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

  /// Hold a real WebDAV GET and queue the same searches that changing
  /// folders in the panel would abandon. No canceled request may reach the
  /// transport, even after the server lets the active reader finish.
  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"] != nil),
    arguments: [false, true])
  func dropQueuedPanelReads(reset: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
    var profile = Profile()
    profile.kind = .dav
    profile.name = "Queued reads"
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
    storage.refresh()
    let activity = try await inspectBusyVolume(storage)
    let start = ContinuousClock.now
    for i in 0..<32 {
      let (parked, signal) = AsyncStream<Void>.makeStream()
      let waiting = Task {
        defer { signal.finish() }
        return try await Storage.$readEnqueued.withValue({ signal.yield() }) {
          try await storage.search("", query: "small")
        }
      }
      var queued = false
      for await _ in parked {
        queued = true
        break
      }
      try #require(queued)
      if reset && i == 31 {
        storage.resetSession()
        do {
          _ = try await waiting.value
          Issue.record("The queued request outlived its session")
        } catch let failure as Failure {
          #expect(failure.status == 502)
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
    print("PANEL_QUEUE", name, time, "discarded=32", "late=0")
  }
#endif
