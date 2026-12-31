import Foundation
import Testing

@testable import MountCore

private func account(port: Int = 3012, id: UUID = UUID()) -> Account {
  var p = Profile()
  p.name = "Rename-\(id.uuidString.prefix(8))"
  p.id = id
  p.kind = .dav
  p.user = "fixture"
  p.host = "127.0.0.1"
  p.port = port
  p.readOnly = false
  p.localDisk = false
  p.allowPlain = true
  return Account(p, secret: "test-only")
}

private typealias Folder = BatchNameFolder

private func item(_ name: String, size: Int64 = 7) -> Entry {
  Entry(name: name, size: size, etag: "\"current\"")
}

private func rule(
  prefix: String = "", suffix: String = "", find: String = "",
  replacement: String = ""
) -> Folder.Rule {
  var change = Folder.Rule()
  change.prefix = prefix
  change.suffix = suffix
  change.find = find
  change.replacement = replacement
  return change
}

@Test func davRenamePreviewsExactNamesAndKeepsExtensions() throws {
  let storage = try Storage(account())
  let eligible = [item("A.txt"), item("B.tar.gz"), item("C"), item("Zé.txt")]
  let excluded = [
    Entry(name: "folder", directory: true), Entry(name: "weak", etag: "W/\"weak\""),
    Entry(name: "plain", etag: "bare"), item(".DS_Store"), item("~$file.docx"),
    item("Mountly-backup-1"), item("mountly-trash-x"), item("Mountly-LOCK-2"),
    item("Mountly-upload-3.partial"), item("hidden:"), item("bad/name"),
    item("duplicate"), item("DUPLICATE"), item("dupliＣate"), item(" .bad"), item("bad."),
  ]
  let folder = try Folder(
    storage, path: "Pasta", session: storage.currentSession,
    entries: (eligible + excluded).reversed())
  #expect(folder.files == eligible && folder.excluded == excluded.count)
  let result = try folder.preview(
    [3, 0, 2, 1], rule: rule(prefix: "Novo ", suffix: " 2", find: "B", replacement: "Backup"))
  #expect(
    result.pairs.map(\.to) == ["Novo A 2.txt", "Novo Backup.tar 2.gz", "Novo C 2", "Novo Zé 2.txt"])
  #expect(result.bytes == 28)
  #expect(result.pairs[0].source(in: result.path) == "Pasta/A.txt")
  #expect(result.pairs[3].destination(in: result.path) == "Pasta/Novo Zé 2.txt")
  #expect(throws: Failure.self) { _ = try folder.preview([0, 4], rule: rule(prefix: "-")) }
  #expect(throws: Failure.self) { _ = try folder.preview([], rule: rule(prefix: "-")) }
  storage.resetSession()
  #expect(throws: Failure.self) { _ = try folder.preview([0], rule: rule(prefix: "-")) }
}

@Test func davRenameRefusesAliasesConflictsPathsAndUnsupportedVolumes() throws {
  let storage = try Storage(account())
  let entries = [
    item("A.txt"), item("AA.txt"), item("e\u{301}A.txt"), Entry(name: "Za.txt", directory: true),
    Entry(name: "BA.txt"),
  ]
  let folder = try Folder(storage, path: "", session: storage.currentSession, entries: entries)
  let a = try #require(folder.files.firstIndex { $0.name == "A.txt" })
  for prefix in [
    "a", "Ａ", "É", "Z", "B", "/bad", "/\u{0301}", "a:b", "a\\b", "\n", ".hidden-", "~$",
    "Mountly-lock-", " ", String(repeating: "é", count: 126),
  ] {
    #expect(throws: Failure.self) { _ = try folder.preview([a], rule: rule(prefix: prefix)) }
  }
  for name in [".", "..", "a/.hidden", "a//b", "b/", "/a", "a/..", "a:bad"] {
    #expect(throws: Failure.self) { try Folder.requirePath(name) }
  }
  #expect(throws: Failure.self) {
    _ = try folder.preview([a], rule: rule(find: "A", replacement: "a"))
  }
  #expect(throws: Failure.self) { _ = try folder.preview([a], rule: rule(replacement: "X")) }
  let joined = try Folder(
    storage, path: "", session: storage.currentSession, entries: [item("a.txt"), item("ax.txt")])
  #expect(throws: Failure.self) {
    _ = try joined.preview([0, 1], rule: rule(prefix: "P", find: "x", replacement: ""))
  }
  let massive = try Folder(
    storage, path: "", session: storage.currentSession,
    entries: [item("A", size: Int64.max), item("B")])
  #expect(throws: Failure.self) { _ = try massive.preview([0, 1], rule: rule(prefix: "P")) }
  var p = storage.profile
  p.localEdits = true
  #expect(!p.allowsDAVRenames)
  p.localEdits = false
  p.readOnly = true
  #expect(!p.allowsDAVRenames)
  p.readOnly = false
  for kind in [Provider.sftp, .ftp, .ftps, .s3, .dropbox, .demo] {
    p.kind = kind
    #expect(!p.allowsDAVRenames)
  }
}

@Test func davRenameRequiresAnExactUnambiguousFreshSource() throws {
  let original = item("café.docx")
  let pair = Folder.Pair(from: original, to: "revisado.docx")
  var changed = original
  changed.etag = "\"changed\""
  for siblings in [
    [], [changed], [item("cafe\u{301}.docx")], [original, item("CAFÉ.docx")],
    [original, original], [original, item("REVISADO.docx")],
  ] {
    #expect(throws: Failure.self) {
      try Folder.validate([pair], against: siblings, in: "", profile: account().profile)
    }
  }
  #expect(throws: EditorSignal.self) {
    try Folder.validate(
      [pair], against: [original, item("~$café.docx")], in: "", profile: account().profile)
  }
  #expect(BatchNameRecord.singleEntry(pair, [original, item(pair.to)]) == nil)
  #expect(BatchNameRecord.singleEntry(pair, [item("REVISADO.docx")]) == nil)
  #expect(BatchNameRecord.singleEntry(pair, [item(pair.to)]) == item(pair.to))
  #expect(BatchNameRecord.singleEntry(pair, [original]) == original)
}

#if DEBUG
  struct DAVRenameLab {
    let profile: Account
    let base: URL
    let journal: URL
    let server: URL
    let reopen: Bool

    init() throws {
      let env = ProcessInfo.processInfo.environment
      let port = try #require(env["MOUNTLY_DAV_RENAME_PORT"].flatMap(Int.init))
      let id = try #require(env["MOUNTLY_DAV_RENAME_ID"].flatMap(UUID.init))
      let path = try #require(env["MOUNTLY_DAV_RENAME_ROOT"])
      base = URL(fileURLWithPath: path, isDirectory: true)
      try #require(base.lastPathComponent.hasPrefix("mountly-rename-"))
      profile = account(port: port, id: id)
      journal = base.appending(path: "history")
      server = base.appending(path: "server")
      reopen = env["MOUNTLY_DAV_RENAME_REOPEN"] != nil
    }

    func review(_ path: String, on storage: Storage) async throws -> BatchNameReview {
      let folder = try await Folder.open(storage, path: path)
      try #require(folder.files.count == 3)
      let plan = try folder.preview(Set(folder.files.indices), rule: rule(prefix: "new-"))
      return try await plan.review()
    }

    func verifyHistory() async throws {
      let storage = try Storage(profile)
      var found = [String: BatchNameRecord]()
      var index = 0
      while true {
        let result = try await BatchReceipts.history(
          profile.profile.id, index: index, base: journal)
        for summary in result.records {
          let row = try await BatchNameRecord.load(summary, profile: profile.profile, base: journal)
          #expect(found.updateValue(row, forKey: row.directory) == nil)
          if row.directory == "lost" {
            var other = profile.profile
            other.root = "different"
            await #expect(throws: Failure.self) {
              _ = try await BatchNameRecord.load(summary, profile: other, base: journal)
            }
          }
        }
        if result.last >= result.total { break }
        index += 1
      }
      let crash = try #require(found["crash"])
      try #require(crash.uncertain == 0 && crash.confirmed == 0)
      #expect(crash.outcome(1) == .missing)
      #expect(!crash.canContinue)
      await #expect(throws: Failure.self) { _ = try await crash.remaining(on: storage) }
      try await verifyRemaining(try #require(found["resume"]), storage: storage)
      #expect(try await crash.observe(on: storage) == .renamed)
      let stable = try #require(found["double"])
      try #require(stable.complete)
      let truncated = try await findRecord(stable)
      let handle = try FileHandle(forWritingTo: stable.url.appending(path: "steps"))
      try handle.truncate(atOffset: 4 * 32)
      try handle.close()
      await #expect(throws: Failure.self) {
        _ = try await BatchNameRecord.load(truncated, profile: profile.profile, base: journal)
      }
      #expect(found["good"]?.complete == true)
      #expect(found["cancel"]?.confirmed == 1 && found["cancel"]?.uncertain == nil)
      #expect(found["same"]?.confirmed == 0)
      #expect(found["locked"]?.uncertain == nil)
      let record = try #require(found["lost"])
      #expect(record.outcome(0) == .confirmed)
      #expect(record.outcome(1) == .uncertain)
      #expect(record.outcome(2) == .unattempted)
      #expect(try await record.observe(on: storage) == .renamed)
      let folder = try await LocalCopyFolder.inspect(base)
      let output = base.appending(path: "recovered.bin")
      try await record.saveOriginal(to: output, in: folder)
      #expect(try Data(contentsOf: output) == Data("unsafe to lose\n".utf8))
      await #expect(throws: (any Error).self) {
        try await record.saveOriginal(to: output, in: folder)
      }
      for mode in ["race", "swap", "corrupt"] {
        let conflict = try #require(found[mode])
        #expect(conflict.uncertain == 0)
        #expect(try await conflict.observe(on: storage) == .inconclusive)
      }
      let bad = record.url.appending(path: "1/upload.data")
      let fresh = base.appending(path: "must-not-exist.bin")
      try Data("unexpected substitute".utf8).write(to: bad, options: .atomic)
      await #expect(throws: (any Error).self) {
        try await record.saveOriginal(to: fresh, in: folder)
      }
      #expect(!FileManager.default.fileExists(atPath: fresh.path))
      let steps = record.url.appending(path: "steps")
      let ledger = try FileHandle(forWritingTo: steps)
      try ledger.write(contentsOf: Data(repeating: 0, count: 32))
      try ledger.close()
      let summary = try await findRecord(record)
      await #expect(throws: Failure.self) {
        _ = try await BatchNameRecord.load(summary, profile: profile.profile, base: journal)
      }
      print(
        "PASS reopened DAV rename history, response loss, no-overwrite export, substituted original and damaged receipt"
      )
    }

    func findRecord(_ record: BatchNameRecord) async throws -> BatchReceipts.Summary {
      var index = 0
      while true {
        let page = try await BatchReceipts.history(profile.profile.id, index: index, base: journal)
        if let row = page.records.first(where: {
          $0.id.lastPathComponent == record.url.lastPathComponent
        }) {
          return row
        }
        guard page.last < page.total else { throw BatchReceipts.damaged }
        index += 1
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DAV_RENAME_PORT"] != nil))
  func davRenameLaboratory() async throws {
    let lab = try DAVRenameLab()
    if let phase = ProcessInfo.processInfo.environment["MOUNTLY_DAV_RENAME_FOLLOW"] {
      try await lab.continueRename(phase)
      return
    }
    if lab.reopen {
      try await lab.verifyHistory()
      return
    }
    let storage = try Storage(lab.profile)
    if ProcessInfo.processInfo.environment["MOUNTLY_DAV_RENAME_STOP"] == "after-move" {
      let change = try await lab.review("crash", on: storage)
      try await storage.observeWriteStages { point in
        // A disposable test process exits without unwinding the writer,
        // after the server acknowledged MOVE and before the read-back.
        if point == "davRenameMoved" { Darwin._exit(82) }
      }
      _ = try await change.execute(base: lab.journal)
      throw Failure("Missing interruption point")
    }
    let fm = FileManager.default
    var limited = lab.profile
    limited.profile.bandwidth = 1024
    let capped = try Storage(limited)
    #expect(try await !capped.batchNameTransport(capped.currentSession).independent)
    do {
      let held = try #require(AuxiliaryRead(storage.profile))
      let shared = try await storage.batchNameTransport(storage.currentSession)
      withExtendedLifetime(held) { #expect(!shared.independent) }
    }
    let slow = try await lab.review("limited", on: capped)
    let cappedResult = try await slow.execute(base: lab.journal)
    #expect(cappedResult.record.complete)
    #expect(capped.activeReservations == 0)
    let pressure = ReadMemory(bytes: 8 << 20)
    let reduced = try Storage(lab.profile, memory: pressure)
    pressure.adjust(.warning)
    #expect(try await !reduced.batchNameTransport(reduced.currentSession).independent)
    var tiny = lab.profile
    tiny.profile.volumeMemory = .quarter
    let small = try Storage(tiny)
    #expect(try await !small.batchNameTransport(small.currentSession).independent)
    print("PASS DAV rename respects bandwidth, per-server limits, pressure and volume budget")
    await #expect(throws: Failure.self) {
      _ = try await lab.review("falseempty", on: storage)
    }
    for mode in [
      "good", "lost", "resume", "conflict", "same", "locked", "race", "swap", "corrupt", "session",
      "cancel",
      "double", "stale", "parent", "incomplete", "busy", "interrupted", "interfered",
    ] {
      let change = try await lab.review(mode, on: storage)
      let remote = lab.server.appending(path: mode)
      switch mode {
      case "same":
        let file = remote.appending(path: "A.bin")
        let date = try #require(
          try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(repeating: 65, count: 15))
        try handle.close()
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let listing = try await storage.batchNameTransport(storage.currentSession).listing(mode)
        try #require(listing.contains(change.preview.pairs[0].from))
      case "stale":
        try Data("modified by another Mac".utf8).write(to: remote.appending(path: "C.dat"))
      case "session": storage.resetSession()
      case "conflict": try Data([7]).write(to: remote.appending(path: "NEW-c.DAT"))
      case "parent": try fm.moveItem(at: remote, to: lab.server.appending(path: "Parent"))
      default: break
      }
      if ["conflict", "stale", "parent", "session"].contains(mode) {
        await #expect(throws: Failure.self) { _ = try await change.execute(base: lab.journal) }
        continue
      }
      let result: BatchNameReview.Result
      if mode == "cancel" {
        let task = Task {
          try await change.execute(base: lab.journal) { completed in
            if completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
          }
        }
        result = try await task.value
      } else if mode == "busy" {
        let active = Task { try await change.execute(base: lab.journal) }
        defer { active.cancel() }
        for name in ["GET", "MOVE"] {
          let signal = lab.base.appending(path: name)
          let deadline = ContinuousClock.now.advanced(by: .seconds(6))
          while !fm.fileExists(atPath: signal.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
          }
          try #require(fm.fileExists(atPath: signal.path))
          #expect(await storage.statistics().streaming)
          let started = ContinuousClock.now
          #expect(throws: Failure.self) {
            _ = try MutationGuard.shared.reserve(lab.profile.profile, ["busy/B.txt"])
          }
          let other = try await storage.finderList("browse-" + name)
          try #require(other.first?.name == "independent.txt")
          print("DAV folder while waiting for", name, started.duration(to: .now))
        }
        result = try await active.value
      } else if mode == "double" {
        let task = Task { try? await change.execute(base: lab.journal) }
        let other = try? await change.execute(base: lab.journal)
        let first = await task.value
        #expect((first == nil) != (other == nil))
        result = try #require(first ?? other)
      } else {
        result = try await change.execute(base: lab.journal)
      }
      let record = result.record
      print(
        "DAV rename", mode, "confirmed", record.confirmed, "uncertain", record.uncertain ?? -1,
        result.interruption ?? "ok")
      switch mode {
      case "good", "double", "busy":
        try #require(record.complete && result.interruption == nil)
        let names = try fm.contentsOfDirectory(atPath: record.url.path)
        #expect(Set(names) == Set(["steps", "writer.lock", "rename.plist", "finish.plist"]))
      case "lost", "resume":
        try #require(record.confirmed == 1 && record.uncertain == 1)
      case "cancel":
        #expect(record.confirmed == 1 && record.uncertain == nil)
      case "interfered":
        #expect(record.confirmed == 0 && record.uncertain == nil && result.interruption != nil)
        let bytes = try Data(contentsOf: record.url.appending(path: "0/upload.data"))
        #expect(bytes.suffix(13) == Data("external edit".utf8))
      case "same", "locked", "incomplete", "interrupted":
        #expect(!fm.fileExists(atPath: record.url.appending(path: "0").path))
        #expect(record.confirmed == 0 && record.uncertain == nil && result.interruption != nil)
      default:
        #expect(record.uncertain == 0 && result.interruption != nil)
      }
      await #expect(throws: Failure.self) { _ = try await change.execute(base: lab.journal) }
      #expect(storage.activeReservations == 0)
      #expect(await !storage.statistics().streaming)
    }
    let permit = try #require(AuxiliaryRead(storage.profile))
    withExtendedLifetime(permit) {}
    print("PASS DAV rename review, execution, cancellation and single-use approval")
  }
#endif
