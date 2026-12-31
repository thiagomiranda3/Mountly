import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  func newCopyAccount(_ api: DropboxAPI, id: UUID = UUID(), bandwidth: Int = 0) throws -> Account {
    var profile = Profile()
    profile.id = id
    profile.bandwidth = bandwidth
    profile.name = "New copy"
    profile.kind = .dropbox
    let account = Account(profile)
    let identity = CloudIdentity(
      provider: .dropbox, subject: "dbid:Example-dummy_12345", address: "info@example.invalid",
      drive: nil, appKey: "exampleAppKey123")
    let access = DropboxAccess(
      owner: profile.id, identity: identity, refresh: "refresh-reader", api: api)
    return try CloudApproval(account, dropbox: access).confirming(account)
  }

  @Test func dropboxNewCopyBindsTheMountedOwnerAndApplication() throws {
    let account = try newCopyAccount(.loopback(1))
    let mounted = try Storage(account)
    #expect(mounted.cloudCopyService == .dropbox)
    #expect(mounted.matchesCloudCopy(account))
    let owner = try account.dropboxCopyIdentity()
    func changed(subject: String? = nil, address: String? = nil, app: String? = nil) throws
      -> Account
    {
      let other = CloudIdentity(
        provider: .dropbox, subject: subject ?? owner.subject, address: address ?? owner.address,
        drive: nil, appKey: app ?? owner.appKey)
      let access = DropboxAccess(
        owner: account.profile.id, identity: other, refresh: "fixture", api: .loopback(1))
      var current = account
      current.dropboxAccess = access
      _ = try current.dropboxCopyIdentity()
      return current
    }
    #expect(try !mounted.matchesCloudCopy(changed(subject: "dbid:Example-dummy_54321")))
    #expect(try !mounted.matchesCloudCopy(changed(address: "other@example.invalid")))
    #expect(try !mounted.matchesCloudCopy(changed(app: "exampleAppKey321")))
    var old = account
    old.profile.catalogRevision = UUID()
    #expect(!mounted.matchesCloudCopy(old))
    var unverified = account
    unverified.dropboxAccess = nil
    #expect(!mounted.matchesCloudCopy(unverified))
    #expect(try Storage(unverified).cloudCopyService == nil)
  }

  @Test func dropboxNewCopyHasSeparateConsentAndNoOtherTargets() async throws {
    let account = try newCopyAccount(.loopback(1))
    let copy = try DropboxLogin(copyFor: account)
    let url = try #require(
      URLComponents(url: copy.authorizationURL, resolvingAgainstBaseURL: false))
    let params = Dictionary(
      uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(url.host == "www.dropbox.com" && url.scheme == "https")
    #expect(
      params["scope"]
        == "account_info.read files.metadata.read files.content.read files.content.write")
    #expect(params["token_access_type"] == "online")
    #expect(params["code_challenge_method"] == "S256")
    #expect(params["include_granted_scopes"] == nil)
    await #expect(throws: Failure.self) {
      try await copy.finish("unused", for: account, api: .loopback(1))
    }
    let read = try DropboxLogin(for: account, appKey: "exampleAppKey123")
    await #expect(throws: Failure.self) { try await read.approveCopy("unused", for: account) }
    var below = account
    below.profile.root = "Team"
    #expect(throws: Failure.self) { try DropboxLogin(copyFor: below) }
    #expect(throws: Failure.self) { try DropboxLogin(copyFor: Account(account.profile)) }
    for name in [
      "", ".", "..", "../team", "team/child", ".hidden", " a", "a ", "a.", "a:b", "a\\b", "a\r\nb",
      "x\u{0}y", String(repeating: "a", count: 256),
    ] {
      #expect(!DropboxCopyPermit.validName(name))
    }
    #expect(DropboxCopyPermit.validName("Relatório 😀.bin"))
    #expect(DropboxAPI.service.address(.upload) == "https://content.dropboxapi.com/2/files/upload")
    #expect(
      DropboxAPI.service.address(.metadata) == "https://api.dropboxapi.com/2/files/get_metadata")
  }

  struct DropboxCopyLab: Sendable {
    let account: Account
    let source: CloudCopySource
    let records: URL

    func authorize(_ mode: String, using login: DropboxLogin? = nil) async throws
      -> DropboxCopyPermit
    {
      let auth = try login ?? DropboxLogin(copyFor: account)
      let url = try #require(
        URLComponents(url: auth.authorizationURL, resolvingAgainstBaseURL: false))
      let challenge = try #require(url.queryItems?.first { $0.name == "code_challenge" }?.value)
      return try await auth.approveCopy(mode + "|" + challenge, for: account)
    }

    func send(_ mode: String) async throws -> DropboxCopyPermit.Outcome {
      let permit = try await authorize(mode)
      try #require(permit.address == "info@example.invalid")
      try #require(String(reflecting: permit) == "DropboxCopyPermit")
      let name = "Relatório \(mode) 😀.bin"
      let before = try await CloudCopyRecord.count(for: account.profile.id, base: records)
      let phases = Mutex<[CloudCopyPhase]>([])
      let outcome = try await permit.send(source, as: name, for: account, recordingAt: records) {
        phase in
        phases.withLock { $0.append(phase) }
      }
      let received = phases.withLock { $0 }
      #expect(received.first == .preparing)
      if outcome == .created {
        #expect(received.last == .checkingVersion)
        #expect(received.contains(.awaitingReceipt))
        if source.size == 0 {
          #expect(received == [.preparing, .awaitingReceipt, .checkingVersion])
        } else {
          #expect(received.contains(.sending(0, source.size)))
          #expect(received.contains(.verifying(0, source.size)))
        }
      }
      await #expect(throws: Failure.self) {
        try await permit.send(source, as: name, for: account, recordingAt: records) { _ in }
      }
      let after = try await CloudCopyRecord.count(for: account.profile.id, base: records)
      try #require(after == before + (outcome == .uncertain ? 1 : 0))
      print("Dropbox copy", mode, outcome)
      return outcome
    }

    func interruptions() async throws {
      let permit = try await authorize("stop")
      let late = Task.detached {
        try await permit.send(
          source, as: "Relatório stop 😀.bin", for: account, recordingAt: records
        ) { phase in
          if case .verifying = phase { withUnsafeCurrentTask { $0?.cancel() } }
        }
      }
      try #require(try await late.value == .uncertain)
      let concurrent = try await authorize("double")
      let completed = await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<8 {
          group.addTask {
            do {
              let result = try await concurrent.send(
                source, as: "Relatório double 😀.bin", for: account, recordingAt: records
              ) { _ in }
              return result == .created
            } catch { return false }
          }
        }
        var count = 0
        for await created in group { if created { count += 1 } }
        return count
      }
      try #require(completed == 1)
      print("PASS cancelled while awaiting verification, one upload from eight concurrent callers")
    }

    func checkBlocked() async throws {
      for mode in ["offline", "more", "less", "other"] {
        await #expect(throws: Failure.self) { try await authorize(mode) }
      }
      for (mode, status) in [
        ("exists", 409), ("unreadable", 502), ("race", 409), ("identical", 409), ("expired", 401),
        ("limit", 429), ("partial", 502), ("encoded", 502),
      ] {
        do {
          _ = try await send(mode)
          Issue.record("Unexpected acceptance of \(mode)")
        } catch let problem as Failure {
          try #require(
            problem.status == status, "\(mode) HTTP \(problem.status) \(problem.message)")
        }
      }
      let permit = try await authorize("cancel")
      let task = Task.detached {
        try await permit.send(
          source, as: "Relatório cancel 😀.bin", for: account, recordingAt: records
        ) { phase in
          if case .sending = phase { withUnsafeCurrentTask { $0?.cancel() } }
        }
      }
      await #expect(throws: CancellationError.self) { try await task.value }
      print(
        "PASS separate scopes, wrong account, existing destinations, races, no renewal or replay")
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_COPY_FIXTURE"] != nil))
  func dropboxCompareRelaunch() async throws {
    let port = try #require(
      ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_COPY_FIXTURE"].flatMap(UInt16.init))
    let account = try newCopyAccount(.loopback(port))
    let other = try newCopyAccount(.loopback(port))
    let root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("other-name.bin")
    var bytes = Data()
    let block = Data(0...255)
    for _ in 0..<(5 * 4096) { bytes.append(block) }
    bytes.append(Data(0..<17))
    try bytes.write(to: url, options: .withoutOverwriting)
    let file = try await CloudCopySource.select(url, for: .dropbox)
    func review(_ mode: String) throws -> DropboxCopyReview {
      try DropboxCopyReview(file, as: "Relatório \(mode) 😀.bin", for: account)
    }
    let lost = try review("lost")
    try #require(String(reflecting: lost) == "DropboxCopyReview")
    await #expect(throws: Failure.self) { try await lost.compare(for: other) }
    var nested = account
    nested.profile.root = "Changed"
    let wrong = nested
    await #expect(throws: Failure.self) { try await lost.compare(for: wrong) }
    try #require(try await lost.compare(for: account) == .matches)
    await #expect(throws: Failure.self) { try await lost.compare(for: account) }
    for (mode, expected) in [
      ("ok", DropboxCopyReview.Result.matches), ("before", .missing), ("damage", .matches),
      ("race", .differs), ("different", .differs), ("expiredread", .matches),
    ] {
      let ref = try review(mode)
      try #require(
        try await ref.compare(for: account, checking: file) == expected, "\(mode) mismatch")
    }
    for mode in [
      "renamed", "otherrev", "changedhash", "vanished", "corrupt", "fault", "invalidread",
      "badsize", "deleted", "unknown",
    ] {
      let ref = try review(mode)
      await #expect(throws: Failure.self) { try await ref.compare(for: account) }
    }
    let emptyURL = root.appendingPathComponent("empty")
    try Data().write(to: emptyURL, options: .withoutOverwriting)
    let empty = try await CloudCopySource.select(emptyURL, for: .dropbox)
    let ref = try DropboxCopyReview(empty, as: "Relatório empty 😀.bin", for: account)
    try #require(try await ref.compare(for: account, checking: empty) == .matches)
    await #expect(throws: Failure.self) { try await ref.compare(for: account, checking: file) }
    bytes[0] ^= 1
    try bytes.write(to: url, options: .atomic)
    await #expect(throws: Failure.self) { try await lost.compare(for: account, checking: file) }
    try #require(try Data(contentsOf: url) == bytes)
    print(
      "PASS read-only confirmation rejected wrong profile, local update, short read and changing remote"
    )
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_COPY_MIB"] != nil))
  func dropboxNewCopyCost() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_DROPBOX_COPY_FIXTURE"].flatMap(UInt16.init))
    let mib = try #require(env["MOUNTLY_DROPBOX_COPY_MIB"].flatMap(Int64.init))
    try #require((1...1024).contains(mib))
    let account = try newCopyAccount(.loopback(port))
    let records = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: records) }
    let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data().write(to: path, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: path) }
    let writing = try FileHandle(forWritingTo: path)
    try writing.truncate(atOffset: UInt64(CloudCopySource.dropboxLimit) + 1)
    await #expect(throws: Failure.self) { try await CloudCopySource.select(path, for: .dropbox) }
    if mib > 150 {
      try markDropboxBlocks(writing, mib: mib)
    } else {
      try writing.truncate(atOffset: UInt64(mib) << 20)
    }
    try writing.close()
    let before = try ProcessSample()
    let start = ContinuousClock.now
    let source = try await CloudCopySource.select(path, for: .dropbox)
    let lab = DropboxCopyLab(account: account, source: source, records: records)
    if env["MOUNTLY_DROPBOX_SESSIONS"] == "1" {
      let limited = try newCopyAccount(.loopback(port), id: account.profile.id, bandwidth: 4096)
      let early = DropboxCopyLab(account: limited, source: source, records: records)
      await #expect(throws: Failure.self) { try await early.send("partearly") }
      try await lab.checkUploadSessions(path: path)
      return
    }
    let outcome = try await lab.send("cost")
    let seconds = start.duration(to: .now)
    let after = try ProcessSample()
    try #require(outcome == .created)
    try #require(try CopyStamp(at: path.path).modified.bytes == mib << 20)
    print(
      "DROPBOX MiB", mib, "maxrss", after.peak, "peak_growth", after.peak - before.peak,
      "phys_delta", Int64(after.memory) - Int64(before.memory), "cpu_us", after.cpu - before.cpu,
      "elapsed", seconds)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_COPY_FIXTURE"] != nil))
  func dropboxNewCopyLab() async throws {
    let port = try #require(
      ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_COPY_FIXTURE"].flatMap(UInt16.init))
    let account = try newCopyAccount(.loopback(port))
    let root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("source.bin")
    let block = Data(0...255)
    var data = Data()
    for _ in 0..<(5 * 4096) { data.append(block) }
    data.append(Data(0..<17))
    try data.write(to: path, options: .withoutOverwriting)
    let source = try await CloudCopySource.select(path, for: .dropbox)
    let records = root.appendingPathComponent("records")
    let lab = DropboxCopyLab(account: account, source: source, records: records)
    try await lab.checkBlocked()
    try await lab.cancelUnresponsiveRequests()
    try await lab.interruptions()
    try #require(try await lab.send("ok") == .created)
    // Cap outbound speed to keep the request in flight even on loopback.
    let limited = try newCopyAccount(.loopback(port), bandwidth: 4096)
    let early = DropboxCopyLab(account: limited, source: source, records: records)
    try #require(try await early.send("earlyok") == .matchingWithoutReceipt)
    for mode in ["lost", "badrefusal"] {
      try #require(try await lab.send(mode) == .matchingWithoutReceipt)
    }
    for mode in [
      "badreceipt", "damage", "late", "moved", "before", "redirect", "replaced",
      "lostauth", "lostscope", "lostlimit",
    ] {
      try #require(try await lab.send(mode) == .uncertain, "\(mode) must not confirm the copy")
    }
    let empty = root.appendingPathComponent("empty")
    try Data().write(to: empty, options: .withoutOverwriting)
    let small = try await CloudCopySource.select(empty, for: .dropbox)
    let other = DropboxCopyLab(account: account, source: small, records: records)
    try #require(try await other.send("empty") == .created)
    try #require(try Data(contentsOf: path) == data)
    let permit = try await lab.authorize("changed")
    data[3] ^= 1
    try data.write(to: path, options: .atomic)
    await #expect(throws: Failure.self) {
      try await permit.send(
        source, as: "Relatório changed 😀.bin", for: account, recordingAt: records
      ) { _ in }
    }
    try #require(try Data(contentsOf: path) == data)
    try #require(account.profile.readOnly && !account.profile.canWrite)
    print("PASS checked large and zero-byte files, no false success, local replacement preserved")
  }
#endif

#if DEBUG
  extension DropboxCopyLab {
    private func checkLoginQueue() async throws {
      // Another request for the same connection is still in the server.
      let login = try DropboxLogin(copyFor: account)
      let (events, notification) = AsyncStream<Void>.makeStream()
      let waiting = Task {
        defer { notification.finish() }
        return try await RecoveryTurns.$queued.withValue({ notification.yield() }) {
          try await authorize("queuedlogin", using: login)
        }
      }
      defer { waiting.cancel() }
      var listener = events.makeAsyncIterator()
      try #require(await listener.next() != nil)
      let start = ContinuousClock.now
      login.cancel()
      await #expect(throws: CancellationError.self) { try await waiting.value }
      #expect(start.duration(to: .now) < .milliseconds(500))

      let api = try #require(account.dropboxAccess?.api)
      let other = try newCopyAccount(api)
      let peer = DropboxCopyLab(account: other, source: source, records: records)
      _ = try await peer.authorize("independent")
    }

    func cancelUnresponsiveRequests(
      _ modes: [String] = [
        "holdgrant", "holdbefore", "holdfinal", "holdconfirm", "holdread", "holdlogin",
      ]
    ) async throws {
      let signals = try #require(ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_SIGNALS"])
      let root = URL(fileURLWithPath: signals, isDirectory: true)
      for mode in modes {
        let signal = root.appendingPathComponent(mode)
        let before = try await CloudCopyRecord.count(for: account.profile.id, base: records)
        let committed = ["holdfinal", "holdconfirm", "holdread", "partfinishhold"].contains(mode)
        let login = try DropboxLogin(copyFor: account)
        let transfer = Task {
          let permit = try await authorize(mode, using: login)
          return try await permit.send(
            source, as: "Relatório \(mode) 😀.bin", for: account, recordingAt: records
          ) { _ in }
        }
        defer { transfer.cancel() }
        let deadline = ContinuousClock.now + .seconds(8)
        while !FileManager.default.fileExists(atPath: signal.path) {
          guard .now < deadline else { throw Failure("No blocked Dropbox request for \(mode)") }
          try await Task.sleep(for: .milliseconds(5))
        }
        if mode == "holdgrant" { try await checkLoginQueue() }
        // Let the channel settle in its network wait before cancelling.
        try await Task.sleep(for: .milliseconds(60))
        let start = ContinuousClock.now
        if mode == "holdlogin" { login.cancel() } else { transfer.cancel() }
        do {
          let result = try await transfer.value
          #expect(committed && result == .uncertain)
        } catch is CancellationError {
          #expect(!committed)
        }
        let elapsed = start.duration(to: .now)
        let after = try await CloudCopyRecord.count(for: account.profile.id, base: records)
        try #require(after == before + (committed ? 1 : 0))
        print("DROPBOX_STOP", mode, elapsed, "pending", after - before)
        #expect(elapsed < .milliseconds(500), "Stalled request did not wake for \(mode)")
      }
    }
  }
#endif
