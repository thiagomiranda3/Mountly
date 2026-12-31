import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  private let interruptedVaults = [
    "cut", "lostPart", "sleep", "race", "failure", "lostCommit", "exit",
  ]

  extension VaultPeer {
    private func saved(_ path: String) throws -> String {
      try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    func downloadLarge(_ phase: String) async throws {
      var config = profile
      config.readOnly = true
      let reader = try Storage(Account(config, secret: "test-only"))
      let plan = try await S3VaultCheck.review(
        on: reader, location: saved("valid.prefix"), expecting: VaultReference(saved("one.id")),
        control: DownloadControl())
      let parent = try await LocalCopyFolder.inspect(root)
      let target = root.appending(path: phase, directoryHint: .isDirectory)
      let control = DownloadControl()
      let start = try ProcessSample()
      if ["read-short", "read-wrong", "read-mixed"].contains(phase) {
        do {
          try await plan.save(on: reader, to: target, in: parent, control: control)
          Issue.record("Unexpected publication after an interrupted or altered response")
        } catch let failure as Failure {
          if phase != "read-short" {
            try #require(failure.message == VaultReference.mismatch.message)
          }
        }
        try #require(!fm.fileExists(atPath: target.path))
      } else {
        let paused = Mutex<Int64>(0)
        try await plan.save(on: reader, to: target, in: parent, control: control) { done, total in
          guard phase == "read-pause", done > 1 << 20, total - done > 1 << 20 else { return }
          let hold = paused.withLock { value in
            guard value == 0 else { return false }
            value = done
            return true
          }
          if hold {
            control.pause()
            control.resume()
          }
        }
        if phase == "read-pause" { try #require(paused.withLock { $0 } > 0) }
      }
      let end = try ProcessSample()
      let residue = try fm.contentsOfDirectory(atPath: root.path).filter {
        $0.hasPrefix(".Mountly-") && $0.hasSuffix(".vault.noindex")
      }
      try #require(residue.isEmpty)
      print(
        "PASS large ciphertext destination", phase, plan.bytes,
        "physical_delta", Int64(end.memory) - Int64(start.memory), "peak_RSS_delta",
        end.peak - start.peak,
        "cpu_us", end.cpu - start.cpu)
    }

    func largeVault(_ tool: URL) async throws {
      let writer = try LocalVault(
        password: saved("secret"), binary: tool,
        base: root.appending(path: "config", directoryHint: .isDirectory))
      let parent = try await LocalCopyFolder.inspect(root)
      let input = try await LocalVault.select(root.appending(path: "input.bin"))
      let target = root.appending(path: "one", directoryHint: .isDirectory)
      try writer.seal(input, to: target, in: parent) { _ in }
      let source = try await LocalCopyFolder.inspect(target)
      let contents = try writer.inspectContents(target, in: source)
      let check = try await contents.verify(identify: true)
      try record("one.id", try #require(check.reference).text)
    }

    func largeSend(_ scenario: String, _ tool: URL) async throws {
      let store = try client()
      let review = try await plan("one", tool: tool, client: store)
      try #require(review.count == 2 && review.bytes > (16 << 20))
      try record(scenario + ".prefix", review.prefix)
      if scenario == "sleep" || scenario == "exit" {
        try await store.observeWriteStages { [weak store] stage in
          guard stage == "firstPart" else { return }
          if scenario == "exit" { _exit(73) }
          store?.resetSession()
        }
      }
      let start = ContinuousClock.now
      let before = try ProcessSample()
      do {
        try await review.send(to: store, control: DownloadControl(), recordingAt: history)
        try #require(scenario == "valid")
      } catch let failure as Failure {
        if scenario == "valid" || scenario == "exit" { throw failure }
        print("EXPECTED", scenario, failure.localizedDescription)
      }
      let after = try ProcessSample()
      print(
        "VAULT_PARTS", scenario, review.bytes, "bytes", start.duration(to: .now),
        "physical_delta", Int64(after.memory) - Int64(before.memory), "peak_RSS_delta",
        after.peak - before.peak)
      await #expect(throws: Failure.self) {
        try await review.send(to: store, control: DownloadControl(), recordingAt: history)
      }
    }

    func largeInspect(overlap: Bool) async throws {
      var config = profile
      config.readOnly = true
      let reader = try Storage(Account(config, secret: "test-only"))
      for missing in ["secret", "one", "input.bin"] {
        try #require(!fm.fileExists(atPath: root.appending(path: missing).path))
      }
      let rows = try await S3BatchRecord.history(profile.id, base: history)
      var pending = [String: String]()
      for name in interruptedVaults { pending[try saved(name + ".prefix")] = name }
      try #require(rows.total == pending.count)
      var page = rows
      while true {
        for entry in page.records {
          let record = try await S3BatchRecord.load(entry, profile: config, base: history)
          let removed = pending.removeValue(forKey: record.prefix)
          let name = try #require(removed)
          try #require(record.header.vault && record.header.local.isEmpty)
          try #require(record.count == 2 && record.confirmed == 0)
          try #require(record.multipartCandidate == record.items[0].key)
          if overlap && name != "exit" { continue }
          let session = reader.currentSession
          let uploads = try await record.pendingUploads(on: reader, session: session)
          if overlap {
            try #require(uploads.attempts.count == 2)
            var sizes = [Int64]()
            for attempt in uploads.attempts {
              let total = try await uploads.parts(of: attempt.id, on: reader)
              try #require(total.count == 1)
              sizes.append(total.bytes)
            }
            try #require(sizes.sorted() == [37, 8 << 20])
            print("PASS two pending uploads with the same key, ignored a longer sibling")
            continue
          }
          if name == "exit" {
            try #require(uploads.attempts.count == 1)
            let attempt = try #require(uploads.attempts.first)
            let total = try await uploads.parts(of: attempt.id, on: reader)
            try #require(total.count == 1 && total.bytes == 8 << 20)
            await #expect(throws: Failure.self) {
              try await uploads.parts(of: UUID(), on: reader)
            }
            let second = try Storage(Account(config, secret: "test-only"))
            await #expect(throws: Failure.self) {
              try await uploads.parts(of: attempt.id, on: second)
            }
            var otherProfile = config
            otherProfile.root = "unrelated"
            let other = try Storage(Account(otherProfile, secret: "test-only"))
            await #expect(throws: Failure.self) {
              try await record.pendingUploads(on: other, session: other.currentSession)
            }
            reader.resetSession()
            await #expect(throws: Failure.self) {
              try await uploads.parts(of: attempt.id, on: reader)
            }
            await #expect(throws: Failure.self) {
              try await record.pendingUploads(on: reader, session: session)
            }
            print(
              "PASS direct multipart lookup, one 8 MiB part, refused stale session and wrong target"
            )
          } else {
            try #require(uploads.attempts.isEmpty)
          }
          let report = try await record.check(using: reader, session: reader.sessionGeneration)
          switch name {
          case "race":
            try #require(report.count(.different) == 1 && report.count(.missing) == 1)
          case "lostCommit":
            try #require(report.count(.unconfirmed) == 1 && report.count(.missing) == 1)
          default:
            try #require(report.count(.missing) == 2)
          }
          print("PASS multipart inspection", name)
        }
        if page.last == page.total { break }
        page = try await S3BatchRecord.history(profile.id, index: page.index + 1, base: history)
      }
      try #require(pending.isEmpty)
      if overlap { return }
      let reference = try VaultReference(saved("one.id"))
      let plan = try await S3VaultCheck.review(
        on: reader, location: saved("valid.prefix"), expecting: reference,
        control: DownloadControl())
      let baseline = try ProcessSample()
      try await plan.verify(on: reader, control: DownloadControl())
      let after = try ProcessSample()
      print(
        "PASS remote verification of a multipart vault", plan.bytes,
        "physical_delta", Int64(after.memory) - Int64(baseline.memory),
        "peak_RSS_delta", after.peak - baseline.peak)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_VAULT_PARTS_STAGE"] != nil))
  func s3VaultPartsFixture() async throws {
    let env = ProcessInfo.processInfo.environment
    let peer = try VaultPeer(env)
    let stage = try #require(env["MOUNTLY_VAULT_PARTS_STAGE"])
    if ["read-short", "read-pause", "read-wrong", "read-ok", "read-resume", "read-mixed"].contains(
      stage)
    {
      try await peer.downloadLarge(stage)
      return
    }
    if stage == "inspect" || stage == "peers" {
      try await peer.largeInspect(overlap: stage == "peers")
      return
    }
    let tool = URL(filePath: try #require(env["MOUNTLY_RCLONE"]))
    switch stage {
    case "build": try await peer.largeVault(tool)
    case "exit": try await peer.largeSend("exit", tool)
    case "send":
      for scenario in ["valid"] + interruptedVaults where scenario != "exit" {
        try await peer.largeSend(scenario, tool)
      }
    default: Issue.record("Unknown multipart stage")
    }
  }
#endif
