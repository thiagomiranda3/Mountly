import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COPY_PHASE"] != nil))
func verifiedCopyRestart() async throws {
  let env = ProcessInfo.processInfo.environment
  let phase = try #require(env["MOUNTLY_COPY_PHASE"])
  let base = URL(filePath: try #require(env["MOUNTLY_COPY_ROOT"]), directoryHint: .isDirectory)
  let dest = base.appendingPathComponent("result.bin")
  let ports = env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) } ?? []
  try #require(ports.count == fixtureProviders.count)
  var p = Profile()
  p.name = "Copy restart"
  p.id = try #require(UUID(uuidString: env["MOUNTLY_COPY_ID"] ?? ""))
  p.kind = .s3
  p.host = "127.0.0.1"
  p.port = ports[3]
  p.allowPlain = true
  p.user = "fixture"
  p.bucket = "mountly-test"
  p.root = "restart"
  let storage = try Storage(Account(p, secret: "test-only"))
  let parent = try await LocalCopyFolder.inspect(base)
  func selection(_ name: URL) async throws -> CopyApproval.Review {
    let proposal = CopyApproval(
      name, in: parent, from: storage, generation: storage.sessionGeneration)
    let reviewed = try await proposal.reviewCheckpoint(for: "input.bin")
    #expect(await storage.statistics().requests == 0)
    return reviewed
  }
  let approval: CopyApproval?
  switch try await selection(dest) {
  case .fresh(let decision):
    try #require(phase == "stop")
    approval = decision
  case .batch: throw Failure("Unexpected folder checkpoint")
  case .unavailable:
    try #require(phase == "reject")
    // Exercise the independent restore guard even without the panel.
    approval = nil
  case .partial(let decision, let saved, let total, let tail):
    try #require(phase != "stop")
    try #require(saved >= 16 << 20 && saved + tail == total)
    if phase == "alternate" {
      let fresh = base.appendingPathComponent("another.bin")
      guard case .fresh(let other) = try await selection(fresh) else {
        throw Failure("Expected a free alternative")
      }
      try await storage.download(
        "input.bin", to: fresh, control: DownloadControl(), verifiedCopy: true,
        approval: other, progress: { _, _ in })
      #expect(await storage.statistics().bytes == total)
      return
    }
    approval = decision
  }
  let control = DownloadControl()
  if phase == "paused" {
    // The process driving the fixture replaces the remote object only
    // after we enter local verification, with the old version in hand.
    control.observePhases { [weak control] state in
      if case .checkingLocal(checked: 1 << 20, saved: _) = state { control?.pause() }
    }
  }
  let peer =
    phase == "paused"
    ? Task {
      defer { control.resume() }
      let end = ContinuousClock.now + .seconds(15)
      while !control.suspended {
        guard ContinuousClock.now < end else { throw Failure("No pause during local check") }
        try await Task.sleep(for: .milliseconds(5))
      }
      #if DEBUG
        while control.parkedCount == 0 {
          guard ContinuousClock.now < end else { throw Failure("Reader did not park") }
          try await Task.sleep(for: .milliseconds(5))
        }
        #expect(control.monitoredReadCount == 0)
      #endif
      #expect(await storage.statistics().bytes == 0)
      try Data().write(to: base.appendingPathComponent("paused"), options: .withoutOverwriting)
      while !FileManager.default.fileExists(atPath: base.appendingPathComponent("changed").path) {
        guard ContinuousClock.now < end else { throw Failure("No peer response") }
        try await Task.sleep(for: .milliseconds(10))
      }
    } : nil
  defer { peer?.cancel() }
  do {
    try await storage.download(
      "input.bin", to: dest, control: control, verifiedCopy: true, approval: approval
    ) { done, total in
      // Leave a complete but unpublished file, including bytes past the last
      // synchronized checkpoint. Do not run cleanup or write a final receipt.
      if phase == "stop", done == total, total > 16 << 20 {
        print("STOP before verification")
        fflush(nil)
        Darwin._exit(71)
      }
      if phase == "race", done == total {
        do {
          try Data("other writer".utf8).write(to: dest, options: .withoutOverwriting)
        } catch { Issue.record(error) }
      }
    }
    try #require(phase == "resume")
    let remaining = try #require(Int64(env["MOUNTLY_COPY_REMAINING"] ?? ""))
    #expect(await storage.statistics().bytes == remaining)
  } catch let error as Failure {
    if phase == "race" {
      let remaining = try #require(Int64(env["MOUNTLY_COPY_REMAINING"] ?? ""))
      #expect(await storage.statistics().bytes == remaining)
      #expect(try Data(contentsOf: dest) == Data("other writer".utf8))
      return
    }
    try #require(phase == "reject" || phase == "paused")
    try await peer?.value
    #expect(error.status == 412)
    #expect(await storage.statistics().bytes == 0)
    #expect(!FileManager.default.fileExists(atPath: dest.path))
  }
}
