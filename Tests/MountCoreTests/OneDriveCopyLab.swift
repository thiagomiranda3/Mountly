import Foundation
import Testing

@testable import MountCore

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ONEDRIVE_COPY_FIXTURE"] != nil))
  func oneDriveCopyLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(UInt16(env["MOUNTLY_ONEDRIVE_COPY_FIXTURE"] ?? ""))
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let records = root.appendingPathComponent("records", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try oneDriveTestAccount(at: root)
    let url = root.appendingPathComponent("Relatório.bin")
    let data = Data(repeating: 77, count: (5 << 20) + 113)
    try data.write(to: url, options: .withoutOverwriting)
    let source = try await CloudCopySource.select(url, for: .oneDrive)
    let name = "Relatório 2026.bin"
    @Sendable func permit(_ mode: String) async throws -> OneDriveCopyPermit {
      let login = try OneDriveCopyLogin(for: account, clientID: oneDriveTestClient)
      let response = try oneDriveReply(login, code: mode)
      return try await login.approve(response, for: account, via: .loopback(port))
    }

    @Sendable func send(_ mode: String) async throws -> OneDriveCopyPermit.Outcome {
      let access = try await permit(mode)
      #expect(access.folderName == "Example" && access.address == account.cloudAddress)
      return try await access.send(source, as: name, for: account, recordingAt: records) { _ in }
    }

    if env["MOUNTLY_ONEDRIVE_REVIEW"] == "1" {
      let same = try await permit("review")
      #expect(try await same.compare(source, as: name, for: account) == .matches)
      let other = try await permit("review-other")
      #expect(try await other.compare(source, as: name, for: account) == .different)
      let missing = try await permit("review-missing")
      #expect(try await missing.compare(source, as: name, for: account) == .absent)
      print("PASS OneDrive verified existing, changed and missing in a new process")
      return
    }

    for mode in ["account", "wrong-drive", "wide", "expired", "shared", "offline", "root-file"] {
      await #expect(throws: Failure.self) { try await permit(mode) }
    }
    for mode in ["exists", "race", "between", "identical"] {
      do {
        _ = try await send(mode)
        Issue.record("Expected a conflict in \(mode)")
      } catch let error as Failure {
        #expect(error.status == 409, "Expected conflict in \(mode)")
      }
    }
    for mode in [
      "redirect", "refused", "displaced", "bad-range", "wrong-host", "expired-session", "stale",
    ] {
      await #expect(throws: Failure.self) { try await send(mode) }
    }
    for mode in ["lost", "bad-receipt"] {
      #expect(try await send(mode) == .matchingWithoutReceipt)
    }
    for mode in [
      "short", "replaced", "bad-cdn", "no-commit", "ambiguous", "wrong-id", "gone",
    ] {
      guard case .uncertain = try await send(mode) else {
        Issue.record("Unconfirmed upload was reported as successful")
        continue
      }
    }
    guard case .uncertain(let check) = try await send("corrupt") else {
      throw Failure("Expected an uncertain result after damaged readback")
    }
    #expect(try await send("new") == .created)
    #expect(try await send("closed") == .created)
    for (mode, length) in [("byte", 1), ("boundary", 5 << 20), ("several", (15 << 20) + 7)] {
      let path = root.appendingPathComponent(mode)
      try Data(repeating: 77, count: length).write(to: path, options: .withoutOverwriting)
      let file = try await CloudCopySource.select(path, for: .oneDrive)
      let single = try await permit(mode)
      #expect(
        try await single.send(file, as: name, for: account, recordingAt: records) { _ in }
          == .created)
    }
    if let directory = env["MOUNTLY_ONEDRIVE_SIGNALS"] {
      for mode in ["stall-auth", "stall-part", "stall-final", "stall-read"] {
        let request = Task { try await send(mode) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !FileManager.default.fileExists(atPath: directory + "/" + mode) {
          try #require(ContinuousClock.now < deadline)
          try await Task.sleep(for: .milliseconds(5))
        }
        if mode == "stall-auth" {
          let peer = try oneDriveTestAccount(at: root.appendingPathComponent("peer"))
          let login = try OneDriveCopyLogin(for: peer, clientID: oneDriveTestClient)
          _ = try await login.approve(
            oneDriveReply(login, code: "independent"), for: peer, via: .loopback(port))
        }
        let at = ContinuousClock.now
        request.cancel()
        let outcome = await request.result
        let elapsed = at.duration(to: .now)
        #expect(elapsed < .seconds(2))
        switch outcome {
        case .success(.uncertain) where mode == "stall-final" || mode == "stall-read":
          break
        case .failure(let error)
        where error is CancellationError && (mode == "stall-auth" || mode == "stall-part"):
          break
        default: Issue.record("Unexpected result after cancelling \(mode)")
        }
        print("PASS OneDrive cancellation", mode, elapsed)
      }
    }
    let once = try await permit("once")
    let accepted = await withTaskGroup(of: Bool.self) { copies in
      for _ in 0..<8 {
        copies.addTask {
          do {
            return try await once.send(source, as: name, for: account, recordingAt: records) { _ in
            } == .created
          } catch { return false }
        }
      }
      var count = 0
      for await success in copies where success { count += 1 }
      return count
    }
    #expect(accepted == 1)
    let swapped = try await permit("local")
    try Data(repeating: 90, count: data.count).write(to: url, options: .atomic)
    await #expect(throws: Error.self) {
      try await swapped.send(source, as: name, for: account, recordingAt: records) { _ in }
    }
    #expect(try Data(contentsOf: url) == Data(repeating: 90, count: data.count))
    // An uncertain response must remain checkable after the user edits the
    // original, without retaining its bytes or permission to upload again.
    #expect(String(reflecting: check) == "OneDriveCopyPermit.Check")
    #expect(throws: Failure.self) {
      try OneDriveCopyLogin(for: account, clientID: UUID().uuidString, checking: check)
    }
    func reauthorize(_ mode: String) async throws -> OneDriveCopyPermit {
      let login = try OneDriveCopyLogin(for: account, clientID: oneDriveTestClient, checking: check)
      return try await login.approve(
        oneDriveReply(login, code: mode), for: account, via: .loopback(port))
    }
    for mode in ["check-moved", "check-folder-gone"] {
      await #expect(throws: Failure.self) { try await reauthorize(mode) }
    }
    let refused = try await reauthorize("check-refused")
    let changed = try await CloudCopySource.select(url, for: .oneDrive)
    await #expect(throws: Failure.self) {
      try await refused.send(changed, as: name, for: account, recordingAt: records) { _ in }
    }
    await #expect(throws: Failure.self) {
      try await refused.checkAttempt(for: account) { _ in }
    }
    let scenarios: [(String, OneDriveCopyPermit.Comparison)] = [
      ("check-same", .matches), ("check-other", .different), ("check-absent", .absent),
      ("check-changed", .changed),
    ]
    for (mode, expected) in scenarios {
      let fresh = try await reauthorize(mode)
      #expect(try await fresh.checkAttempt(for: account) { _ in } == expected)
      await #expect(throws: Failure.self) {
        try await fresh.checkAttempt(for: account) { _ in }
      }
    }
    #expect(try Data(contentsOf: url) == Data(repeating: 90, count: data.count))
    print("PASS pinned attempt after original changed, no new app folder or reupload")
    print("PASS OneDrive account, app folder, conflict, missing receipt, reread and 8 callers")
  }

  /// Include file selection, local snapshot, all requests and independent
  /// readback. Generating the deterministic fixture is outside the sample.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ONEDRIVE_COST_MIB"] != nil))
  func oneDriveCopyCost() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_ONEDRIVE_COPY_FIXTURE"].flatMap(UInt16.init))
    let mib = try #require(env["MOUNTLY_ONEDRIVE_COST_MIB"].flatMap(Int.init))
    try #require((1...1024).contains(mib))
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let records = root.appendingPathComponent("records", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try oneDriveTestAccount(at: root)
    let url = root.appendingPathComponent("measured.bin")
    try await cloudCopyPattern(url, mib: mib, service: .oneDrive)
    let before = try ProcessSample()
    let start = ContinuousClock.now
    let login = try OneDriveCopyLogin(for: account, clientID: oneDriveTestClient)
    let reply = try oneDriveReply(login, code: "measured")
    let access = try await login.approve(reply, for: account, via: .loopback(port))
    let source = try await CloudCopySource.select(url, for: .oneDrive)
    let result = try await access.send(
      source, as: "Relatório 2026.bin", for: account, recordingAt: records
    ) { _ in }
    let elapsed = start.duration(to: .now)
    let after = try ProcessSample()
    try #require(result == .created)
    try #require(try CopyStamp(at: url.path).modified.bytes == Int64(mib) << 20)
    print(
      "ONEDRIVE MiB", mib, "maxrss", after.peak, "peak_growth", after.peak - before.peak,
      "phys_delta", Int64(after.memory) - Int64(before.memory),
      "cpu_us", after.cpu - before.cpu, "elapsed", elapsed)
  }
#endif
