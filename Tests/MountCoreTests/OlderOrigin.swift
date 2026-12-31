#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  /// Three independent processes. The fixture owns the server, silently
  /// restores old bytes between phases and checks every remote version.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RETURN_DIR"] != nil))
  func olderOriginReturns() async throws {
    let env = ProcessInfo.processInfo.environment
    let work = URL(fileURLWithPath: try #require(env["MOUNTLY_RETURN_DIR"]))
    let phase = try #require(env["MOUNTLY_RETURN_PHASE"])
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",")
    try #require(ports.count == fixtureProviders.count)
    let input = try Data(contentsOf: work.appending(path: "input"))
    let prior = try Data(contentsOf: work.appending(path: "prior"))
    let path = "shared.txt"
    for (kind, port) in zip(fixtureProviders, ports) {
      let local = work.appending(path: kind.rawValue)
      let base = local.appending(path: "Pending")
      var profile = Profile()
      profile.kind = kind
      profile.name = "Return-" + kind.rawValue
      profile.host = "127.0.0.1"
      profile.port = try #require(Int(port))
      profile.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      profile.user = "fixture"
      profile.readOnly = false
      profile.allowPlain = true
      profile.root = profile.name
      if kind == .s3 { profile.bucket = "mountly-return" }
      let uuid = try String(contentsOf: local.appending(path: "profile"), encoding: .utf8)
      profile.id = try #require(UUID(uuidString: uuid))
      if profile.kind.usesFTP { profile.exclusiveFTPWriter = true }
      let account = Account(profile, secret: "test-only")
      let client = try Storage(account)

      if phase == "publish" {
        let previous = try await client.stat(path)
        let journal = try Journal(
          profile: profile, path: path, size: Int64(input.count), version: previous.etag, base: base
        )
        let handle = try FileHandle(forWritingTo: journal.file)
        try handle.write(contentsOf: input)
        try handle.synchronize()
        try handle.close()
        let digest = try fileDigest(journal.file)
        try journal.beginUpload(digest)
        try await client.observeWriteStages { [weak client] stage in
          if stage == "verifying" { client?.resetSession() }
        }
        do {
          try await client.apply(
            .put(journal.file, previous), to: path, expected: digest, journal: journal)
          Issue.record("Acknowledged across a reset for \(kind.rawValue)")
        } catch let failure as Failure { try #require(failure.status == 502) }
        try #require(client.sessionGeneration == 1)
        try journal.record("unconfirmed")
        continue
      }

      let pending = try Journal.pending(profile.id, base: base)
      try #require(pending.count == 1)
      let record = try PendingUpload(folder: pending[0])
      try #require(record.state == "unconfirmed" && record.path == path)
      try #require(record.matches(profile))
      if phase == "offline" {
        try #require(try record.export(to: local.appending(path: "export")))
        #expect(await client.statistics().requests == 0)
        continue
      }

      try #require(phase == "review")
      let returned = try await client.stat(path)
      let bytes = try await client.read(path, entry: returned, at: 0, count: prior.count)
      try #require(bytes == prior)
      let approval = client.currentSession
      let other = try Storage(account)
      await #expect(throws: Failure.self) {
        try await record.recover(using: other, approved: approval)
      }
      #expect(await other.statistics().requests == 0)
      client.resetSession()
      let before = await client.statistics().requests
      do {
        let copy = try await record.recover(using: client, approved: approval)
        Issue.record("Expired approval wrote \(copy) on \(kind.rawValue)")
        continue
      } catch let failure as Failure { try #require(failure.status == 502) }
      #expect(await client.statistics().requests == before)
      try #require(try PendingUpload(folder: record.id) == record)
      let recovered = try await record.recover(using: client, approved: client.currentSession)
      let copy = try await client.stat(recovered)
      let saved = try await client.read(recovered, entry: copy, at: 0, count: input.count)
      #expect(saved == input)
      #expect(try PendingUpload(folder: record.id) == record)
      #expect(try record.export(to: local.appending(path: "second-export")))
      try recovered.write(to: local.appending(path: "copy"), atomically: true, encoding: .utf8)
    }
  }
#endif
