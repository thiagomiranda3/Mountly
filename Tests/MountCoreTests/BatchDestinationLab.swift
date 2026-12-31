#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  private struct DestinationLab {
    let profile: Profile
    let base: URL
    let operation: BatchNameOperation
    let root: URL

    init(_ env: [String: String]) throws {
      var p = Profile()
      p.id = try #require(env["MOUNTLY_DEST_ID"].flatMap(UUID.init))
      p.name = "Copies between folders"
      p.host = "127.0.0.1"
      p.port = try #require(env["MOUNTLY_DEST_PORT"].flatMap(Int.init))
      p.allowPlain = true
      p.user = "fixture"
      p.readOnly = false
      p.localDisk = false
      if let prefix = env["MOUNTLY_DEST_PREFIX"] {
        try #require(UUID(uuidString: prefix) != nil)
        p.kind = .s3
        p.bucket = "mountly-test"
        p.root = prefix
        operation = .duplicateS3
      } else {
        p.kind = .dav
        operation = .duplicateDAV
      }
      profile = p
      root = URL(filePath: try #require(env["MOUNTLY_DEST_BASE"]), directoryHint: .isDirectory)
      try #require(root.lastPathComponent.hasPrefix("mountly-batch-folders-"))
      base = root.appending(path: "reports", directoryHint: .isDirectory)
    }

    func destination(_ mode: String) -> String {
      mode == "root" ? "" : mode + "/To +#"
    }

    func exercise() async throws {
      let storage = try Storage(Account(profile, secret: "test-only"))
      for mode in [
        "plain", "rename", "root", "lost", "race", "alias", "cancel", "before",
        "occupied", "locked", "missing", "stale",
      ] {
        let folder = try await BatchNameFolder.open(
          storage, path: mode + "/From", operation: operation)
        try #require(folder.files.count == 3)
        var rule = BatchNameFolder.Rule()
        if mode == "rename" || mode == "root" { rule.prefix = mode + "-" }
        let names = Set(folder.files.indices)
        let target = destination(mode)
        if mode == "locked" {
          await #expect(throws: EditorSignal.self) {
            try await folder.preview(names, rule: rule, copyTo: target)
          }
          continue
        }
        if mode == "occupied" || mode == "missing" {
          await #expect(throws: Failure.self) {
            try await folder.preview(names, rule: rule, copyTo: target)
          }
          continue
        }
        let plan = try await folder.preview(names, rule: rule, copyTo: target)
        #expect(plan.copyTo == target && plan.path == mode + "/From")
        #expect(plan.pairs.map(\.to) == folder.files.map { rule.prefix + $0.name })
        let review = try await plan.review()
        if mode == "before" {
          try Data().write(to: root.appending(path: "reviewed"), options: .withoutOverwriting)
          await #expect(throws: Failure.self) { try await review.execute(base: base) }
          continue
        }
        if mode == "stale" {
          storage.resetSession()
          await #expect(throws: Failure.self) { try await review.execute(base: base) }
          continue
        }
        let result = try await Task {
          try await review.execute(base: base) { count in
            if mode == "cancel" && count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
          }
        }.value
        let record = result.record
        #expect(record.copyTo == target && record.directory == plan.path)
        #expect(storage.activeReservations == 0)
        await #expect(throws: Failure.self) { try await review.execute(base: base) }
        switch mode {
        case "plain", "rename", "root":
          try #require(
            record.complete && result.interruption == nil, "\(mode) \(result.interruption ?? "")")
        case "cancel":
          #expect(record.confirmed == 1 && record.uncertain == nil && record.unattempted == 2)
        default:
          #expect(
            record.confirmed == 1 && record.uncertain == 1 && record.unattempted == 1, "\(mode)")
        }
        print("PASS folder copy", profile.kind, mode, record.confirmed, record.uncertain ?? -1)
      }
      storage.resetSession()
      _ = await storage.statistics()
    }

    func reopen() async throws {
      let storage = try Storage(Account(profile, secret: "test-only"))
      let first = try await BatchReceipts.history(profile.id, index: 0, base: base)
      let second = try await BatchReceipts.history(profile.id, index: 1, base: base)
      try #require(first.total == 7 && first.records.count + second.records.count == 7)
      for row in first.records + second.records {
        let record = try await BatchNameRecord.load(
          row, profile: profile, base: base, operation: operation)
        let mode = record.directory.remoteParent
        try #require(record.copyTo == destination(mode))
        if record.complete { continue }
        if mode == "alias" {
          await #expect(throws: Failure.self) { try await record.observe(on: storage) }
          await #expect(throws: Failure.self) { try await record.remaining(on: storage) }
          continue
        }
        if mode == "race" {
          #expect(try await record.observe(on: storage) == .inconclusive)
          continue
        }
        if mode == "lost" {
          #expect(try await record.observe(on: storage) == .duplicated)
        }
        try #require(mode == "lost" || mode == "cancel")
        let plan = try await record.remaining(on: storage)
        try #require(
          plan.copyTo == destination(mode) && plan.pairs.count == (mode == "lost" ? 1 : 2))
        let result = try await plan.review().execute(base: base)
        try #require(result.record.complete && result.record.copyTo == record.copyTo)
        await #expect(throws: Failure.self) { try await record.remaining(on: storage) }
      }
      storage.resetSession()
      _ = await storage.statistics()
      print("PASS folder copy restart, two reviewed continuations, no replay", profile.kind)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DEST_PORT"] != nil))
  func batchDestinationLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let lab = try DestinationLab(env)
    if env["MOUNTLY_DEST_REOPEN"] == "1" {
      try await lab.reopen()
    } else {
      try await lab.exercise()
    }
  }
#endif
