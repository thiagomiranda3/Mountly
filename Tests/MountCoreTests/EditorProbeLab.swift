import Foundation
import Testing

@testable import MountCore

/// Use the same sampling order for all bounded editor checks. The
/// high-water mark for the full listing starts where the first probe ended.
enum EditorProbeLab {
  static func compare(
    _ label: String, check: Account, baseline: Account, count: Int
  ) async throws {
    let before = try ProcessSample()
    let from = ContinuousClock.now
    let result = try await check.testConnection()
    let elapsed = from.duration(to: .now)
    let sample = try ProcessSample()
    #expect(result == .available)
    print(
      label, "editor probe", elapsed, "CPU us", sample.cpu - before.cpu, "peak delta",
      sample.peak - before.peak, "memory delta", Int64(sample.memory) - Int64(before.memory))

    let mark = ContinuousClock.now
    let storage = try Storage(baseline)
    let entries = try await storage.list("")
    let fullTime = mark.duration(to: .now)
    let full = try ProcessSample()
    #expect(entries.count == count)
    print(
      label, "editor full", entries.count, fullTime, "CPU us", full.cpu - sample.cpu, "peak delta",
      full.peak - sample.peak)
  }

  static func cancel(_ draft: Account, after marker: String) async throws {
    let browsing = try Storage(draft)
    let session = browsing.sessionGeneration
    let pending = Task { try await draft.testConnection() }
    defer { pending.cancel() }
    for _ in 0..<350 {
      if FileManager.default.fileExists(atPath: marker) { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(FileManager.default.fileExists(atPath: marker))
    let before = ContinuousClock.now
    pending.cancel()
    await #expect(throws: CancellationError.self) { _ = try await pending.value }
    let delay = before.duration(to: .now)
    #expect(delay < .seconds(2))
    #expect(browsing.sessionGeneration == session)
    #expect(try await browsing.list("", session: session).map(\.name) == ["fresh.txt"])
    print(
      "PASS cancelled a stalled", draft.profile.kind.rawValue,
      "probe while preserving the other session in", delay)
  }
}
