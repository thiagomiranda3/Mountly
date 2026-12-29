#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  private let batchEnvironment = ProcessInfo.processInfo.environment

  @Test(.enabled(if: batchEnvironment["MOUNTLY_BATCH_DIR"] != nil))
  func reviewedBatchRestart() async throws {
    let env = batchEnvironment
    let work = URL(fileURLWithPath: try #require(env["MOUNTLY_BATCH_DIR"]), isDirectory: true)
    let local = work.appendingPathComponent("Local")
    let base = work.appendingPathComponent("Batches")
    let stop = env["MOUNTLY_BATCH_PHASE"] == "stop"
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    let index = try #require(fixtureProviders.firstIndex(of: .s3))
    try #require(ports.count == fixtureProviders.count)
    var profile = Profile()
    profile.id = try #require(UUID(uuidString: env["MOUNTLY_BATCH_PROFILE"] ?? ""))
    profile.name = "Interrupted batch"
    profile.kind = .s3
    profile.host = "127.0.0.1"
    profile.port = ports[index]
    profile.user = "fixture"
    profile.allowPlain = true
    profile.bucket = "mountly-batch"
    profile.root = "review"
    profile.readOnly = !stop
    let account = Account(profile, secret: "test-only")
    let storage = try Storage(account)
    if stop {
      let plan = try await TransferPreview.load(from: .local(local), to: .remote(storage, ""))
      let reviewed = try await plan.selectS3Additions().prepare()
      try #require(reviewed.selection.files == 4 && reviewed.selection.markers == 1)
      let attempts = Mutex(0)
      try await storage.observeWriteStages { stage in
        guard stage == "verifying" else { return }
        let count = attempts.withLock {
          $0 += 1
          return $0
        }
        if count == 2 {
          // No defers. The server has the second PUT but no receipt was written.
          FileHandle.standardError.write(Data("STOP before second receipt\n".utf8))
          _exit(86)
        }
      }
      try await reviewed.send(control: DownloadControl(), recordingAt: base)
      Issue.record("Publication unexpectedly reached completion")
      return
    }

    let pending = try await S3BatchRecord.history(profile.id, base: base).records
    try #require(pending.count == 1)
    let record = try await S3BatchRecord.load(pending[0], profile: profile, base: base)
    #expect(record.confirmed == 1 && record.count == 5 && record.bytes == 20)
    #expect(record.paths(0..<10) == ["A-sent", "B-unknown", "C-third", "D-later", "Empty/"])
    #expect(storage.transportHealth.requests == 0)
    let session = storage.sessionGeneration
    if env["MOUNTLY_BATCH_PHASE"] == "race" {
      let task = Task {
        try await record.check(using: storage, session: session) { sample in
          if case .reading(let number, _, _) = sample, number == 2 {
            withUnsafeCurrentTask { $0?.cancel() }
          }
        }
      }
      await #expect(throws: CancellationError.self) { try await task.value }
      #expect(storage.transportHealth.operations["GET"] == 1)

      var writer = account
      writer.profile.readOnly = false
      let peer = writer
      let other = work.appendingPathComponent("Retained/D-later")
      await #expect(throws: Failure.self) {
        try await record.check(using: storage, session: session) { sample in
          if sample == .validating {
            do {
              try Remote(peer).call(
                peer.profile.url("D-later"), headers: ["If-None-Match: *"], upload: other)
            } catch { Issue.record(error) }
          }
        }
      }
      #expect(storage.transportHealth.operations["PUT"] == nil)
      #expect(try await S3BatchRecord.history(profile.id, base: base).total == 1)
      print("PASS interrupted batch opened with read-only profile, stopped and changed by a peer")
      return
    }
    let result = try await record.check(using: storage, session: session)
    if env["MOUNTLY_BATCH_PHASE"] == "later" {
      #expect(result.paths(.different, 0..<10) == ["A-sent", "C-third"])
      #expect(result.paths(.missing, 0..<10) == ["B-unknown", "D-later"])
      #expect(result.paths(.unconfirmed, 0..<10) == ["Empty/"])
      #expect(result.count(.confirmed) == 0 && result.received == 10)
    } else {
      #expect(result.paths(.confirmed, 0..<10) == ["A-sent"])
      #expect(result.paths(.unconfirmed, 0..<10) == ["B-unknown", "Empty/"])
      #expect(result.paths(.different, 0..<10) == ["C-third"])
      #expect(result.paths(.missing, 0..<10) == ["D-later"])
      #expect(result.received == 15)
      #expect(storage.transportHealth.operations["GET"] == 3)
    }
    #expect(
      storage.transportHealth.operations.keys.allSatisfy { ["GET", "HEAD", "LIST"].contains($0) })
    #expect(try await S3BatchRecord.history(profile.id, base: base).total == 1)
    print("PASS interrupted batch opened with read-only profile")
  }
#endif
