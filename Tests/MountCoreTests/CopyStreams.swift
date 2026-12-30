import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG || MOUNTLY_BENCH
  private struct CopySample {
    var first: ContinuousClock.Instant?
    var progress: ContinuousClock.Instant?
    var stopped: ContinuousClock.Instant?
    var finished: ContinuousClock.Instant?
    var fastFinished: ContinuousClock.Instant?
    var pending = 0
    var retryOffset: Int64 = 0
    var blocks = 0
    var prior: Int64 = 0
    var largest: Int64 = 0
    var firstSize: Int64 = 0
    var reduced: Int64 = 0
    var paused = false
  }

  private func microseconds(_ t: ContinuousClock.Instant?, from start: ContinuousClock.Instant)
    -> Int64
  {
    guard let t else { return -1 }
    let span = start.duration(to: t).components
    return span.seconds * 1_000_000 + span.attoseconds / 1_000_000_000_000
  }

  /// The Python peer counts ranges independently and checks the exact offset
  /// of recovery. This process only measures the client, never the HTTP server.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COPY_SERVER"] != nil))
  func streamCopyLaboratory() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_COPY_SERVER"].flatMap(Int.init))
    let cases = try #require(env["MOUNTLY_COPY_SCENARIOS"]).split(separator: ",").map(String.init)
    let expected = try #require(env["MOUNTLY_COPY_HASH"].flatMap { Data(base64Encoded: $0) })
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    var profile = Profile()
    profile.name = "Stream"
    profile.kind = env["MOUNTLY_COPY_KIND"] == "s3" ? .s3 : .dav
    profile.host = "127.0.0.1"
    profile.allowPlain = true
    profile.port = port
    profile.user = "fixture"
    if profile.kind == .s3 { profile.bucket = "mountly-test" }
    let memory = ReadMemory(bytes: 8 << 20)
    let storage = try Storage(Account(profile, secret: "test-only"), memory: memory)

    for name in cases {
      let mode = name.split(separator: "-").first
      let interrupted = [
        "stalled", "busy", "changed", "cut", "refused", "paused", "stopped", "reused",
      ]
      .contains(String(mode ?? ""))
      let shouldFail = mode == "changed" || mode == "refused" || mode == "reused"
      let cancelled = mode == "split" || mode == "stopped"
      let pair = mode != "solo" && mode != "cancel" && mode != "pressure"
      let path = name + ".bin"
      let item = try await storage.stat(path)
      let size = item.size
      try #require(item.versioned && size >= 4 << 20)
      let a = CopyDestination(root.appendingPathComponent(name + "-a"))
      let b = CopyDestination(root.appendingPathComponent(name + "-b"))
      let observed = Mutex(CopySample())
      let blocker = Mutex<Task<Void, Never>?>(nil)
      a.control.copyProbe = { [weak control = a.control] pos in
        observed.withLock { state -> Duration? in
          if state.first == nil {
            state.first = .now
            state.firstSize = pos
          }
          let count = pos - state.prior
          state.largest = max(count, state.largest)
          state.prior = pos
          if mode == "pressure" {
            if pos >= 2 << 20 && !state.paused {
              memory.adjust(.warning)
              state.paused = true
            }
            // Allow the bounded, already delivered blocks to drain.
            if pos >= 4 << 20 { state.reduced = max(state.reduced, count) }
          }
          state.blocks += 1
          if state.pending > 0 {
            state.pending -= 1
            if state.pending == 0 {
              state.retryOffset = pos
              if mode == "stopped" {
                state.stopped = .now
                control?.cancel()
              } else if mode == "paused", let control {
                control.pause()
                Task {
                  try? await Task.sleep(for: .milliseconds(100))
                  control.resume()
                }
              }
            }
          }
          guard !state.paused else { return nil }
          if mode == "late" && pos >= size - (1 << 20) {
            state.paused = true
            return .milliseconds(240)
          }
          if interrupted && pos >= 256 << 10 {
            state.paused = true
            // The pipe caps this reader at four unacknowledged blocks,
            // including the current one. The next three are still queued.
            state.pending = 3
            return .milliseconds(1100)
          }
          if (mode == "cancel" || mode == "split") && pos >= 256 << 10 {
            state.paused = true
            state.stopped = .now
            control?.cancel()
          }
          return nil
        }
      }
      let start = ContinuousClock.now
      let before = try ProcessSample()
      let initial = storage.transportHealth.operations["GET", default: 0]
      let displayed = Mutex<Int64>(0)
      let draw: @MainActor @Sendable (Int64, Int64) -> Void = { done, total in
        let first = displayed.withLock { prior in
          defer { prior = done }
          return prior == 0 && done > 0
        }
        if first { usleep(400_000) }
      }
      let updates = CopyUpdates(draw)
      let progress: @Sendable (Int, Int64, Int64) async -> Void = { index, done, total in
        guard index == 0 else { return }
        if done > 0 {
          let first = observed.withLock { sample in
            guard sample.progress == nil else { return false }
            sample.progress = .now
            return true
          }
          if mode == "interface" { updates.report(done, total) }
          if first && mode == "worker" {
            // Model an asynchronous checkpoint that completes independently
            // of unrelated blocking work on Swift's global executor.
            blocker.withLock { task in
              task = Task.detached {
                try? await Task.sleep(for: .milliseconds(20))
                usleep(400_000)
              }
            }
            await withCheckedContinuation { done in
              DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(60)) {
                done.resume()
              }
            }
          }
        } else if mode == "startup" {
          try? await Task.sleep(for: .milliseconds(60))
        }
      }
      if pair {
        let saved = try await storage.downloadPair(
          path, entry: item, first: a, second: b, progress: progress
        ) { index, _ in
          observed.withLock { sample in
            if index == 0 { sample.finished = .now } else { sample.fastFinished = .now }
          }
        }
        if shouldFail {
          try #require(saved.count == 2 && saved[1] == .saved)
          if case .failed = saved[0] {} else { Issue.record("Published changed copy") }
        } else {
          try #require(saved == (cancelled ? [.cancelled, .saved] : [.saved, .saved]))
        }
      } else {
        do {
          try await storage.download(path, to: a.url, control: a.control, verifiedCopy: true) {
            await progress(0, $0, $1)
          }
          #expect(mode != "cancel")
        } catch is CancellationError { try #require(mode == "cancel") }
      }
      let end = ContinuousClock.now
      let after = try ProcessSample()
      if mode == "interface" {
        await updates.finish()
        #expect(displayed.withLock { $0 } == size)
      }
      if mode == "worker" {
        let task = try #require(blocker.withLock { $0 })
        await task.value
      }
      let deadline = ContinuousClock.now.advanced(by: .seconds(5))
      while await storage.statistics().streaming {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(2))
      }
      if mode == "pressure" { memory.adjust(.normal) }
      let stats = observed.withLock { $0 }
      let reads = storage.transportHealth.operations["GET", default: 0] - initial
      let stopped = stats.stopped.map { microseconds(stats.finished ?? end, from: $0) } ?? -1
      let fast = microseconds(stats.fastFinished, from: start)
      let elapsed = microseconds(end, from: start)
      let first = microseconds(stats.first, from: start)
      let update = microseconds(stats.progress, from: start)
      print(
        "COPY_LOAD name=\(name) us=\(elapsed) first_us=\(first) progress_us=\(update)"
          + " cancel_us=\(stopped) blocks=\(stats.blocks) cpu_us=\(after.cpu - before.cpu)"
          + " peak_bytes=\(after.peak) footprint=\(after.memory) read_peak=\(memory.snapshot.peak)"
          + " gets=\(reads) retry=\(stats.retryOffset) other_us=\(fast)"
          + " first_bytes=\(stats.firstSize) largest=\(stats.largest) reduced=\(stats.reduced)")
      if mode == "cancel" || cancelled || shouldFail {
        if !shouldFail { #expect(stats.stopped != nil) }
        #expect(!FileManager.default.fileExists(atPath: a.url.path))
      } else {
        try #require(try fileDigest(a.url) == expected)
        try FileManager.default.removeItem(at: a.url)
      }
      if pair {
        try #require(try fileDigest(b.url) == expected)
        try FileManager.default.removeItem(at: b.url)
      }
      #expect(memory.snapshot.bytes <= memory.snapshot.limit)
      if !interrupted {
        #expect(memory.snapshot.bytes == 0)
      }
      if env["MOUNTLY_COPY_KIB"] == "0", mode == "pressure" {
        try #require(size >= 8 << 20)
        #expect(stats.firstSize == 128 << 10)
        #expect(stats.largest <= 256 << 10)
        #expect(stats.reduced == 128 << 10)
      }
    }
  }
#endif
