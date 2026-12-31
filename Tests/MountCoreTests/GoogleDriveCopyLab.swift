import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  private let driveCopyName = "Relatório 2026.bin"
  private let driveTestSize = (5 << 20) + 113

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_GOOGLE_COPY_FIXTURE"] != nil))
  func googleDriveCopyLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_GOOGLE_COPY_FIXTURE"].flatMap(UInt16.init))
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let records = root.appendingPathComponent("records", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try googleDriveTestAccount(at: root)
    let url = root.appendingPathComponent("Relatório.bin")
    let data = Data(repeating: 77, count: driveTestSize)
    try data.write(to: url, options: .withoutOverwriting)
    let file = try await CloudCopySource.select(url, for: .googleDrive)

    @Sendable func prepare(_ mode: String, _ source: CloudCopySource) async throws
      -> GoogleDriveCopyPermit
    {
      let access = try await simulatedDriveCopy(account, scenario: mode, port: port)
      let permit = try await GoogleDriveCopyPermit.prepare(
        source, as: driveCopyName, for: account, using: access)
      #expect(permit.name == driveCopyName && permit.address == account.googleDriveCopyAddress)
      #expect(permit.fileID == "Drive_id_" + mode)
      return permit
    }

    @Sendable func send(_ mode: String) async throws -> GoogleDriveCopyPermit.Outcome {
      try await prepare(mode, file).send(for: account, recordingAt: records)
    }

    for mode in [
      "wrong-id", "twice", "throttle", "no-permission", "redirect", "session-path", "bad-location",
      "two-locations", "post-conflict", "offline-start", "wrong-part", "short-range", "no-range",
      "two-ranges", "range-redirect", "ack-body", "incomplete", "offline-part",
    ] {
      await #expect(throws: Failure.self, "Should reject \(mode)") { try await send(mode) }
    }
    for mode in ["new", "created", "race", "identical", "without-hash", "closed", "cookie"] {
      #expect(try await send(mode) == .created, "Expected a new copy in \(mode)")
    }
    #expect(try await send("lost") == .matchingWithoutReceipt)
    for mode in [
      "lost-before", "corrupt", "partial-read", "compressed", "truncated", "changed-version",
      "changed-parent", "changed-head", "replaced", "different-size", "trash", "owner", "shortcut",
      "another-drive", "hash-mismatch", "wrong-name", "receipt-id", "receipt-malformed", "conflict",
      "expired-final", "media-redirect", "stale", "read-offline",
    ] {
      guard case .uncertain(let record) = try await send(mode) else {
        Issue.record("Unexpected success after \(mode)")
        continue
      }
      #expect(record.fileID == "Drive_id_" + mode && record.name == driveCopyName)
    }

    for (mode, length) in [("byte", 1), ("boundary", 5 << 20), ("several", (15 << 20) + 7)] {
      let path = root.appendingPathComponent(mode)
      try Data(repeating: 77, count: length).write(to: path, options: .withoutOverwriting)
      let source = try await CloudCopySource.select(path, for: .googleDrive)
      let permit = try await prepare(mode, source)
      let phases = Mutex<[CloudCopyPhase]>([])
      let result = try await permit.send(for: account, recordingAt: records) { phase in
        phases.withLock { $0.append(phase) }
      }
      #expect(result == .created)
      let values = phases.withLock { $0 }
      #expect(values.first == .preparing && values.last == .checkingVersion)
      #expect(values.contains(.awaitingReceipt) && values.contains(.verifying(0, Int64(length))))
    }
    if let directory = env["MOUNTLY_GOOGLE_SIGNALS"] {
      for mode in ["local-part", "local-final"] {
        let path = root.appendingPathComponent(mode)
        try data.write(to: path, options: .withoutOverwriting)
        let selected = try await CloudCopySource.select(path, for: .googleDrive)
        let permit = try await prepare(mode, selected)
        let transfer = Task { try await permit.send(for: account, recordingAt: records) }
        let signal = URL(fileURLWithPath: directory).appendingPathComponent(mode)
        let limit = ContinuousClock.now.advanced(by: .seconds(12))
        while !FileManager.default.fileExists(atPath: signal.path) {
          try #require(ContinuousClock.now < limit)
          try await Task.sleep(for: .milliseconds(5))
        }
        let replacement = Data(repeating: 90, count: data.count)
        if mode == "local-part" {
          // In-place edit between two acknowledged ranges.
          let handle = try FileHandle(forWritingTo: path)
          try handle.write(contentsOf: replacement)
          try handle.close()
        } else {
          try replacement.write(to: path, options: .atomic)
        }
        try Data().write(to: signal.appendingPathExtension("edited"), options: .withoutOverwriting)
        switch await transfer.result {
        case .success(.uncertain(let attempt)) where mode == "local-final":
          #expect(attempt.fileID == permit.fileID)
        case .failure(let error as Failure) where mode == "local-part":
          #expect(error.status == 412)
        default: Issue.record("Unrecognized local edit at \(mode)")
        }
        #expect(try Data(contentsOf: path) == replacement)
      }
      for mode in ["stall-id", "stall-part", "stall-final", "stall-read"] {
        let task = Task { try await send(mode) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !FileManager.default.fileExists(atPath: directory + "/" + mode) {
          try #require(ContinuousClock.now < deadline)
          try await Task.sleep(for: .milliseconds(5))
        }
        let start = ContinuousClock.now
        task.cancel()
        let result = await task.result
        let elapsed = start.duration(to: .now)
        #expect(elapsed < .seconds(2))
        switch result {
        case .success(.uncertain) where mode == "stall-final" || mode == "stall-read": break
        case .failure(let error)
        where error is CancellationError && (mode == "stall-id" || mode == "stall-part"): break
        default: Issue.record("Unexpected cancellation outcome \(mode)")
        }
        print("PASS Drive cancellation", mode, elapsed)
      }
    }

    let once = try await prepare("once", file)
    let accepted = await withTaskGroup(of: Bool.self) { copies in
      for _ in 0..<16 {
        copies.addTask { (try? await once.send(for: account, recordingAt: records)) == .created }
      }
      var count = 0
      for await success in copies where success { count += 1 }
      return count
    }
    #expect(accepted == 1)
    let fresh = try await prepare("profile", file)
    var changed = account
    changed.profile.id = UUID()
    let replacement = changed
    await #expect(throws: Failure.self) {
      try await fresh.send(for: replacement, recordingAt: records)
    }
    await #expect(throws: Failure.self) { try await fresh.send(for: account, recordingAt: records) }
    let local = try await prepare("local", file)
    guard case .uncertain(let check) = try await send("pending") else {
      Issue.record("Expected an uncertain final response")
      return
    }
    #expect(String(reflecting: check) == "GoogleDriveCopyPermit.Check")
    #expect(throws: Failure.self) {
      try check.validate(check.identity, profile: account.profile, client: "other")
    }
    await #expect(throws: Failure.self) {
      try await simulatedDriveCopy(replacement, scenario: "moved", port: port, checking: check)
    }
    let pinned = try await simulatedDriveCopy(
      account, scenario: "pinned", port: port, checking: check)
    await #expect(throws: Failure.self) {
      try await GoogleDriveCopyPermit.prepare(
        file, as: driveCopyName, for: account, using: pinned)
    }
    let edited = Data(repeating: 90, count: data.count)
    try edited.write(to: url, options: .atomic)
    await #expect(throws: Error.self) { try await local.send(for: account, recordingAt: records) }
    let reviews: [(String, GoogleDriveCopyPermit.Comparison)] = [
      ("check-same", .matches), ("check-different", .different), ("check-missing", .unavailable),
      ("check-changed", .changed),
    ]
    for (mode, expected) in reviews {
      let access = try await simulatedDriveCopy(
        account, scenario: mode, port: port, checking: check)
      let actual = try await check.compare(for: account, using: access)
      #expect(actual == expected)
      await #expect(throws: Failure.self) {
        try await check.compare(for: account, using: access)
      }
    }
    #expect(try Data(contentsOf: url) == edited)
    print(
      "PASS Drive pre-generated IDs, partial acknowledgements, distinct copies, 16 callers, pinned check after local edit"
    )
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_GOOGLE_COST_MIB"] != nil))
  func googleDriveCopyCost() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_GOOGLE_COPY_FIXTURE"].flatMap(UInt16.init))
    let mib = try #require(env["MOUNTLY_GOOGLE_COST_MIB"].flatMap(Int.init))
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let records = root.appendingPathComponent("records", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try googleDriveTestAccount(at: root)
    let url = root.appendingPathComponent("measured.bin")
    try await cloudCopyPattern(url, mib: mib, service: .googleDrive)
    let before = try ProcessSample()
    let start = ContinuousClock.now
    let source = try await CloudCopySource.select(url, for: .googleDrive)
    let access = try await simulatedDriveCopy(account, scenario: "measured", port: port)
    let permit = try await GoogleDriveCopyPermit.prepare(
      source, as: driveCopyName, for: account, using: access)
    let result = try await permit.send(for: account, recordingAt: records)
    let elapsed = start.duration(to: .now)
    let after = try ProcessSample()
    try #require(result == .created)
    try #require(try CopyStamp(at: url.path).modified.bytes == Int64(mib) << 20)
    print(
      "GOOGLE_DRIVE MiB", mib, "maxrss", after.peak, "peak_growth", after.peak - before.peak,
      "phys_delta", Int64(after.memory) - Int64(before.memory), "cpu_us", after.cpu - before.cpu,
      "elapsed", elapsed)
  }
#endif
