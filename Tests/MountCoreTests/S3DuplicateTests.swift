import Foundation
import Synchronization
import Testing

@testable import MountCore

private typealias Names = BatchNameFolder

private func duplicateProfile() -> Profile {
  var profile = Profile()
  profile.kind = .s3
  profile.name = "S3 Copies"
  profile.host = "127.0.0.1"
  profile.port = 3012
  profile.user = "fixture"
  profile.allowPlain = true
  profile.readOnly = false
  profile.bucket = "mountly-test"
  return profile
}

private func duplicateRule() -> Names.Rule {
  var rule = Names.Rule()
  rule.prefix = "new-"
  return rule
}

@Test func s3DuplicateRequiresANetworkWriterAndStrongKeys() throws {
  var profile = duplicateProfile()
  #expect(profile.batchNameOperation == .duplicateS3)
  #expect(!profile.allowsDAVRenames)
  profile.readOnly = true
  #expect(profile.batchNameOperation == nil)
  profile.readOnly = false
  profile.localEdits = true
  #expect(profile.batchNameOperation == nil)
  for kind in [Provider.sftp, .ftp, .ftps, .demo, .dropbox, .crypt] {
    profile.kind = kind
    #expect(profile.batchNameOperation == nil)
  }
  let current = Entry(name: "Café.dat", size: 7, etag: "\"fresh\"")
  let storage = try Storage(Account(duplicateProfile(), secret: "test-only"))
  let entries = [
    current, Entry(name: "folder", directory: true),
    Entry(name: "empty-tag", etag: "\"\""), Entry(name: "weak", etag: "abc"),
    Entry(name: "huge", size: Int64.max, etag: "\"ok\""),
    Entry(name: "Mountly-trash-box", etag: "\"ok\""),
  ]
  let names = try Names(storage, path: "Here", session: storage.currentSession, entries: entries)
  #expect(names.files == [current])
  let plan = try names.preview([0], rule: duplicateRule())
  #expect(plan.operation == .duplicateS3)
  #expect(plan.pairs.map(\.to) == ["new-Café.dat"])
  let conflict = try Names(
    storage, path: "Here", session: storage.currentSession,
    entries: entries + [Entry(name: "NEW-ＣＡＦE\u{301}.dat", directory: true)])
  #expect(throws: Failure.self) { try conflict.preview([0], rule: duplicateRule()) }
  storage.resetSession()
  #expect(throws: Failure.self) { try names.preview([0], rule: duplicateRule()) }
}

@Test func s3DuplicateRejectsLongKeysBeforeApproval() throws {
  let root = Array(repeating: String(repeating: "x", count: 200), count: 5).joined(separator: "/")
  var profile = duplicateProfile()
  profile.root = root
  let storage = try Storage(Account(profile, secret: "test-only"))
  let file = Entry(name: String(repeating: "é", count: 9), size: 0, etag: "\"current\"")
  let names = try Names(storage, path: "", session: storage.currentSession, entries: [file])
  #expect(try profile.path(file.name).utf8.count == 1023)
  #expect(throws: Failure.self) { try names.preview([0], rule: duplicateRule()) }
}

@Test func s3DuplicateProofRequiresBothUnambiguousNames() throws {
  let a = Entry(name: "Café", size: 5, etag: "\"first\"")
  let b = Entry(name: "new-Café", size: 5, etag: "\"second\"")
  let pair = Names.Pair(from: a, to: b.name)
  func proof(_ items: [Entry]) -> BatchNameRecord.Copies? {
    BatchNameRecord.Copies(pair, entries: items)
  }
  #expect(proof([a, b])?.duplicate == b)
  #expect(proof([a])?.original == a)
  #expect(proof([a, b, Entry(name: "New-Cafe")])?.duplicate == b)
  for items in [
    [], [b], [a, a], [a, b, b], [a, a, b],
    [a, b, Entry(name: "NEW-CAFÉ")],
    [a, Entry(name: "new-Cafe\u{301}", size: b.size, etag: b.etag)],
    [a, Entry(name: b.name, size: 1, etag: b.etag)],
    [a, Entry(name: b.name, directory: true)],
    [Entry(name: a.name, size: a.size, etag: b.etag), b],
  ] {
    #expect(proof(items) == nil)
  }
}

#if DEBUG
  private struct DuplicateLab {
    let profile: Profile
    let base: URL
    let scenario: String

    init(_ env: [String: String], scenario: String) throws {
      let peer = try ContainerPeer(env, kind: .s3, scenario: scenario)
      var p = peer.profile
      p.id = try #require(env["MOUNTLY_DUPLICATE_ID"].flatMap(UUID.init(uuidString:)))
      profile = p
      self.scenario = scenario
      base = peer.base.appending(path: "records", directoryHint: .isDirectory)
    }

    private func cancelDuringRequest(
      _ task: Task<BatchNameReview.Result, Error>, done: borrowing Mutex<Bool>
    ) async throws {
      let folder = base.deletingLastPathComponent()
      let ready = folder.appending(path: scenario + ".ready")
      let release = folder.appending(path: scenario + ".release")
      defer {
        try? Data().write(to: release, options: .withoutOverwriting)
        task.cancel()
      }
      let limit = ContinuousClock.now + .seconds(6)
      while !FileManager.default.fileExists(atPath: ready.path) {
        try #require(!done.withLock({ $0 }) && ContinuousClock.now < limit)
        try await Task.sleep(for: .milliseconds(5))
      }
      let start = ContinuousClock.now
      task.cancel()
      if scenario == "stop-commit" {
        // Never abandon a submitted mutation on the transport. The client
        // should wait for this response and not start another operation.
        try await Task.sleep(for: .milliseconds(180))
        #expect(!done.withLock { $0 })
      } else {
        while !done.withLock({ $0 }) && ContinuousClock.now < start + .seconds(2) {
          try await Task.sleep(for: .milliseconds(5))
        }
        #expect(done.withLock { $0 })
      }
      print("CANCEL_BATCH", scenario, "returned", done.withLock { $0 }, start.duration(to: .now))
    }

    func execute() async throws {
      let store = try Storage(Account(profile, secret: "test-only"))
      let folder = try await Names.open(store, path: scenario)
      try #require(folder.files.count == 3)
      let plan = try folder.preview([0, 1, 2], rule: duplicateRule())
      try #require(plan.operation == .duplicateS3)
      try #require(plan.pairs.map(\.to) == ["new-A.bin", "new-B +#.txt", "new-Café.dat"])
      let approval = try await plan.review()
      if scenario == "crash" {
        try await store.observeWriteStages { stage in
          if stage == "s3DuplicateVerified" { Darwin._exit(83) }
        }
      }
      if scenario == "stale" {
        store.resetSession()
        await #expect(throws: Failure.self) { try await approval.execute(base: base) }
        #expect(!FileManager.default.fileExists(atPath: base.path))
        return
      }
      let ended = Mutex(false)
      let writing = Task {
        defer { ended.withLock { $0 = true } }
        return try await approval.execute(base: base) { count in
          if scenario == "session", count == 1 { store.resetSession() }
          if scenario == "cancel", count == 1 {
            withUnsafeCurrentTask { $0?.cancel() }
          }
        }
      }
      if scenario.hasPrefix("stop-") {
        try await cancelDuringRequest(writing, done: ended)
      }
      let result = try await writing.value
      await #expect(throws: Failure.self) { try await approval.execute(base: base) }
      let row = result.record
      #expect(store.activeReservations == 0)
      #expect(row.pairs.count == 3)
      #expect(row.header.format == .duplicateS3)
      #expect(row.canContinue == (row.unattempted > 0))
      if row.canContinue {
        try row.withRemaining(profile: profile) { _ in }
      }
      #expect(row.complete == (scenario == "good"))
      #expect((result.interruption == nil) == row.complete)
      switch scenario {
      case "good":
        try #require(row.confirmed == 3, "\(result.interruption ?? "")")
      case "tamper":
        #expect(row.confirmed == 0 && row.uncertain == nil)
      case "session", "cancel":
        #expect(row.confirmed == 1 && row.uncertain == nil)
      case "zero":
        #expect(row.confirmed == 2 && row.uncertain == nil)
      case "alias":
        #expect(row.confirmed == 2 && row.uncertain == 2)
        #expect(!row.canContinue)
      case "stop-read", "stop-commit", "stop-tags", "stop-check":
        #expect(row.confirmed == 0 && row.uncertain == 0)
        #expect(row.outcome(1) == .unattempted)
        #expect(result.interruption == L("Operação cancelada."))
      case "lost", "race", "changed", "wrong":
        #expect(row.confirmed == 1 && row.uncertain == 1)
        #expect(row.outcome(2) == .unattempted)
      default:
        Issue.record("Unexpected completion of \(scenario)")
      }
      print(
        "PASS S3 duplicates", scenario, row.confirmed, row.uncertain ?? -1,
        result.interruption ?? "complete")
    }
  }
#endif

#if DEBUG
  extension DuplicateLab {
    private func reports() async throws -> [BatchNameRecord] {
      var records = [BatchNameRecord]()
      var page = 0
      repeat {
        let history = try await BatchReceipts.history(profile.id, index: page, base: base)
        for summary in history.records {
          let record = try await BatchNameRecord.load(summary, profile: profile, base: base)
          records.append(record)
          if scenario != "observe" { continue }
          var other = profile
          other.kind = .dav
          await #expect(throws: Failure.self) {
            try await BatchNameRecord.load(summary, profile: other, base: base)
          }
        }
        page += 1
        if records.count >= history.total { break }
        try #require(!history.records.isEmpty && page < 8)
      } while true
      return records
    }

    func resume(_ name: String) async throws {
      let store = try Storage(Account(profile, secret: "test-only"))
      let history = try await reports()
      let row = try #require(history.first { $0.directory == name })
      try #require(row.canContinue)
      var wrong = profile
      wrong.bucket += "-other"
      let other = try Storage(Account(wrong, secret: "test-only"))
      await #expect(throws: Failure.self) { try await row.remaining(on: other) }
      if name == "race" || name == "session" {
        // Source changed or another client already took the last name.
        await #expect(throws: Failure.self) { try await row.remaining(on: store) }
        print("PASS S3 duplicate refused a stale selection", name)
        return
      }
      let plan = try await row.remaining(on: store)
      let count = name == "lost" ? 1 : 2
      try #require(plan.pairs == Array(row.pairs.suffix(count)))
      #expect(plan.pairs.count == row.unattempted)
      #expect(plan.bytes == (count == 1 ? 0 : 10))
      if name == "stop-tags" {
        await #expect(throws: Failure.self) { try await plan.review() }
        print("PASS S3 duplicate rejected changed bytes behind the same ETag")
        return
      }
      let checked = try await plan.review()
      try #require(checked.digests == Array(row.header.digests.suffix(count)))
      if name == "stop-check" {
        let ledger = row.url.appendingPathComponent(BatchNameRecord.steps)
        let file = try FileHandle(forWritingTo: ledger)
        try file.truncate(atOffset: 0)
        try file.close()
        await #expect(throws: Failure.self) { try await row.remaining(on: store) }
        await #expect(throws: Failure.self) { try await checked.execute(base: base) }
        print("PASS S3 duplicate rejected missing intent even after review")
        return
      }
      let otherApproval = try await plan.review()
      let result = try await checked.execute(base: base)
      try #require(result.record.complete && result.interruption == nil)
      #expect(result.record.header.id != row.header.id)
      #expect(result.record.pairs == plan.pairs)
      await #expect(throws: Failure.self) { try await row.remaining(on: store) }
      await #expect(throws: Failure.self) { try await otherApproval.execute(base: base) }
      await #expect(throws: Failure.self) { try await checked.execute(base: base) }
      #expect(store.activeReservations == 0)
      print("PASS S3 duplicate continued", name, count)
    }

    func continued() async throws {
      let store = try Storage(Account(profile, secret: "test-only"))
      let history = try await reports()
      try #require(history.count == 17)
      for name in ["lost", "cancel"] {
        let records = history.filter { $0.directory == name }
        try #require(records.count == 2)
        let row = try #require(records.first { $0.continued })
        let copy = try #require(records.first { $0.complete })
        #expect(row.finish?.successor == copy.header.id)
        let linked = try await row.continuation(profile: profile)
        #expect(linked.url == copy.url && linked.complete)
        await #expect(throws: Failure.self) { try await copy.continuation(profile: profile) }
        #expect(copy.pairs == Array(row.pairs.suffix(row.unattempted)))
        #expect(row.uncertain == (name == "lost" ? 1 : nil))
        for record in records {
          #expect(!record.canContinue)
          await #expect(throws: Failure.self) { try await record.remaining(on: store) }
        }
      }
      print("PASS S3 duplicate continuation survived restart without replay")
    }

    func reopen() async throws {
      let store = try Storage(Account(profile, secret: "test-only"))
      var results = [String: BatchNameRecord]()
      for record in try await reports() {
        try #require(results.updateValue(record, forKey: record.directory) == nil)
      }
      try #require(results.count == 15)
      let ambiguous = try #require(results["alias"])
      #expect(ambiguous.uncertain == 2 && !ambiguous.canContinue)
      await #expect(throws: Failure.self) { try await ambiguous.observe(on: store) }
      for label in ["lost", "wrong", "crash", "race", "changed"] {
        let row = try #require(results[label])
        let i = try #require(row.uncertain)
        #expect(i == (label == "crash" ? 0 : 1))
        let observation = try await row.observe(on: store)
        if label == "race" || label == "changed" {
          #expect(observation == .inconclusive)
        } else {
          #expect(observation == .duplicated)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: row.url.path)
        #expect(!names.contains(String(i)))
      }
      for label in ["stop-read", "stop-commit", "stop-tags", "stop-check"] {
        let record = try #require(results[label])
        let checked = try await record.observe(on: store)
        #expect(record.uncertain == 0)
        #expect(
          checked == (label == "stop-read" || label == "stop-commit" ? .duplicated : .original))
      }
      #expect(results["good"]?.complete == true)
      #expect(results["tamper"]?.confirmed == 0)
      #expect(results["session"]?.confirmed == 1)
      #expect(results["cancel"]?.confirmed == 1)
      #expect(results["zero"]?.confirmed == 2)
      for key in ["good", "crash"] {
        let record = try #require(results[key])
        #expect(!record.canContinue)
        if key == "crash" { #expect(record.outcome(1) == .missing) }
        await #expect(throws: Failure.self) { try await record.remaining(on: store) }
      }
      print("PASS S3 duplicate history and uncertain copies without replay")
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DUPLICATE_SCENARIO"] != nil))
  func s3DuplicateLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let stage = try #require(env["MOUNTLY_DUPLICATE_SCENARIO"])
    let lab = try DuplicateLab(env, scenario: stage)
    if stage == "observe" {
      try await lab.reopen()
    } else if stage.hasPrefix("resume-") {
      try await lab.resume(String(stage.dropFirst("resume-".count)))
    } else if stage == "continued" {
      try await lab.continued()
    } else {
      try await lab.execute()
    }
  }
#endif
