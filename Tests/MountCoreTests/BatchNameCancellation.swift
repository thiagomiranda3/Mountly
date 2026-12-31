import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  /// The server acknowledges a blocked request, then withholds every byte
  /// until the client has cancelled and completed an unrelated follow-up.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_NAME_BARRIER_PORT"] != nil))
  func cancelSilentBatchReads() async throws {
    let env = ProcessInfo.processInfo.environment
    let base = URL(filePath: try #require(env["MOUNTLY_NAME_BARRIER"]))
    let port = try #require(env["MOUNTLY_NAME_BARRIER_PORT"].flatMap(Int.init))
    try #require(
      base.lastPathComponent.hasPrefix("mountly-names-") && (1024...65535).contains(port))
    for kind in [Provider.dav, .s3] {
      for limited in [true, false] {
        for stage in ["list", "body", "empty"] {
          let name = "names-\(kind == .s3 ? "s3" : "dav")-\(limited ? "shared" : "extra")-\(stage)"
          var p = Profile()
          p.name = "Batch cancellation"
          p.user = "fixture"
          p.host = "127.0.0.1"
          p.allowPlain = true
          p.port = port
          p.kind = kind
          p.root = name
          if kind == .s3 { p.bucket = "mountly-test" }
          p.readOnly = false
          if limited { p.bandwidth = 1024 }
          let store = try Storage(Account(p, secret: "test-only"))
          try await interruptNameRead(
            stage, name: name, base: base, store: store, shared: limited)
        }
      }
    }
  }

  private func interruptNameRead(
    _ stage: String, name: String, base: URL, store: Storage, shared: Bool
  ) async throws {
    let channel = try await store.batchNameTransport(store.currentSession)
    try #require(channel.independent == !shared)
    let started = base.appending(path: name + ".started")
    let release = base.appending(path: name)
    let done = Mutex(false)
    let entry = Entry(name: "file", size: stage == "empty" ? 0 : 77, etag: "\"v1\"")
    let reader = Task {
      defer { done.withLock { $0 = true } }
      if stage == "list" {
        _ = try await channel.listing("")
      } else {
        _ = try await channel.digest("file", entry: entry)
      }
    }
    defer {
      try? Data().write(to: release, options: .withoutOverwriting)
      reader.cancel()
    }
    let deadline = ContinuousClock.now + .seconds(5)
    while !FileManager.default.fileExists(atPath: started.path) {
      try #require(!done.withLock({ $0 }) && ContinuousClock.now < deadline)
      try await Task.sleep(for: .milliseconds(5))
    }
    let before = ContinuousClock.now
    reader.cancel()
    while !done.withLock({ $0 }) && ContinuousClock.now < before + .seconds(2) {
      try await Task.sleep(for: .milliseconds(5))
    }
    let completed = done.withLock { $0 }
    print(
      "BATCH_STOP", name, "parallel", channel.independent, "stopped", completed,
      before.duration(to: .now))
    try #require(completed)
    await #expect(throws: CancellationError.self) { try await reader.value }
    #expect(store.readWaiters.count == 0)
    let other = Entry(name: "next", size: 4, etag: "\"v1\"")
    let digest = try await channel.digest("next", entry: other)
    #expect(digest.count == 32)
    #expect(store.readWaiters.count == 0)
  }
#endif
