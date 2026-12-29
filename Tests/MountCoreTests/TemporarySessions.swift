#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  /// Only the disposable loopback fixture can supply these temporary keys.
  /// No invocation of aws, user configuration or real AWS account is needed.
  private struct STSTrial: Sendable {
    let root: URL
    let port: Int
    let realExpiry: Bool
    let length = (16 << 20) + 397
    let byte = UInt8(75)
    let cases = ["read-late", "read-renew", "write-late", "write-renew", "uncertain"]
    var journals: URL { root.appendingPathComponent("Journals") }

    func account(_ name: String) throws -> Account {
      var p = Profile()
      p.kind = .s3
      p.name = name
      p.bucket = "mountly-test"
      p.root = "sts-lab"
      p.port = port
      p.host = "127.0.0.1"
      p.allowPlain = true
      p.readOnly = false
      p.user = "123456789012"
      let identity = root.appendingPathComponent("id-" + name)
      if FileManager.default.fileExists(atPath: identity.path) {
        p.id = try #require(UUID(uuidString: String(contentsOf: identity, encoding: .utf8)))
      } else {
        try Data(p.id.uuidString.utf8).write(to: identity, options: .withoutOverwriting)
      }
      let source: Profile = {
        var value = p
        value.host = ""
        value.port = 443
        value.allowPlain = false
        value.awsProfile = "test-only"
        return value
      }()
      let session = AWSSession { args, _ in
        if args.first == "configure" {
          return try Data(contentsOf: root.appendingPathComponent("current.json"))
        }
        guard args.first == "sts" else { throw Failure("Unknown test call") }
        // MinIO has AssumeRole but lacks the AWS CLI identity call.
        return try JSONSerialization.data(withJSONObject: ["Account": source.user])
      }
      let profile = p
      var account = Account(profile)
      account.awsSession = session
      let marker = root.appendingPathComponent("paused-" + name)
      let released = root.appendingPathComponent("continue")
      let once = Mutex(false)
      account.fixtureSession = { url, start in
        func resolve() throws -> AWSSession.Keys {
          let virtual = !realExpiry && FileManager.default.fileExists(atPath: released.path)
          return try session.resolve(source, now: Date().addingTimeInterval(virtual ? 910 : 0))
        }
        let suspend: Bool
        if name.hasPrefix("read") {
          suspend = start > 0 && url.contains("/" + name + ".bin")
        } else if name == "uncertain" {
          suspend = url.contains("?uploadId=")
        } else {
          suspend = url.contains("?partNumber=2&")
        }
        guard suspend,
          once.withLock({ done in
            if done { return false }
            done = true
            return true
          })
        else { return try resolve() }
        let alreadyPrepared = name.hasSuffix("-late") ? try resolve() : nil
        try Data([1]).write(to: marker, options: .withoutOverwriting)
        let end = ContinuousClock.now + .seconds(realExpiry ? 970 : 65)
        while !FileManager.default.fileExists(atPath: released.path) {
          if ContinuousClock.now > end { throw Failure("Missing STS release signal") }
          Thread.sleep(forTimeInterval: realExpiry ? 1 : 0.05)
        }
        return try alreadyPrepared ?? resolve()
      }
      return account
    }

    func read(_ name: String) async throws {
      let storage = try Storage(account(name), blockKiB: 64)
      let key = name + ".bin"
      let entry = try await storage.stat(key)
      let block = Data(repeating: byte, count: 65536)
      let first = try await storage.read(key, entry: entry, at: 0, count: block.count)
      try #require(first == block, "First STS range differs")
      if name == "read-late" {
        do {
          _ = try await storage.read(key, entry: entry, at: 2 << 20, count: block.count)
          Issue.record("Expired request was not rejected")
        } catch let failure as Failure {
          #expect([400, 401, 403].contains(failure.status))
        }
      }
      let second = try await storage.read(key, entry: entry, at: 2 << 20, count: block.count)
      try #require(second == block, "Second STS range differs")
      #expect(try await storage.stat(key) == entry)
    }

    func write(_ name: String) async throws {
      let storage = try Storage(account(name))
      let key = name + ".bin"
      let journal = try Journal(
        profile: storage.profile, path: key, size: Int64(length), version: "", base: journals)
      try Data(repeating: byte, count: length).write(to: journal.file)
      let digest = try fileDigest(journal.file)
      try journal.beginUpload(digest)
      do {
        try await storage.apply(
          .put(journal.file, nil), to: key, expected: digest, journal: journal)
        try #require(name == "write-renew", "Unexpected automatic replay")
        try journal.confirmed()
      } catch let failure as Failure {
        guard name != "write-renew" else { throw failure }
        if name == "write-late" { #expect([400, 401, 403].contains(failure.status)) }
        try journal.record("unconfirmed")
        let pending = try PendingUpload(folder: journal.folder)
        #expect(pending.matches(storage.profile))
        #expect(try pending.hasVerifiedPayload())
        // Reconnect with the current session, never resubmit the write.
        storage.refresh()
        if name == "uncertain" {
          let file = try await storage.stat(key)
          #expect(file.size == Int64(length))
        } else {
          await #expect(throws: Failure.self) { try await storage.stat(key) }
        }
      }
    }

    func reopen() throws {
      for name in ["write-late", "uncertain"] {
        let profile = try account(name).profile
        let path = journals.appendingPathComponent(profile.id.uuidString)
        let list = try FileManager.default.contentsOfDirectory(
          at: path, includingPropertiesForKeys: nil)
        try #require(list.count == 1)
        let item = try PendingUpload(folder: list[0])
        #expect(item.matches(profile))
        #expect(item.path == name + ".bin" && item.state == "unconfirmed")
        #expect(try item.hasVerifiedPayload())
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_STS_ROOT"] != nil))
  func temporarySessions() async throws {
    let env = ProcessInfo.processInfo.environment
    let trial = STSTrial(
      root: URL(filePath: try #require(env["MOUNTLY_STS_ROOT"]), directoryHint: .isDirectory),
      port: try #require(Int(env["MOUNTLY_STS_PORT"] ?? "")),
      realExpiry: env["MOUNTLY_STS_TEST"] == "wait")
    try #require(trial.root.lastPathComponent == "TemporarySessions")
    if env["MOUNTLY_STS_REOPEN"] == "1" {
      try trial.reopen()
      print("PASS restarted with verified staged bytes and no second publication")
      return
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
      for name in trial.cases {
        group.addTask {
          if name.hasPrefix("read") {
            try await trial.read(name)
          } else {
            try await trial.write(name)
          }
          print("PASS temporary session", name)
        }
      }
      try await group.waitForAll()
    }
  }
#endif
