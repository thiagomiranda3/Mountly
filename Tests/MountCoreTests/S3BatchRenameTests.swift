import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test func s3BatchRenameIsIndependentOfCopyAndDAVReceipts() throws {
  let action = BatchNameOperation.renameS3
  #expect(action.rawValue == 4)
  #expect(!action.duplicating)
  #expect(action.provider == .s3)
  #expect(action.root.lastPathComponent == "S3Renames")
  for other in [BatchNameOperation.duplicateDAV, .duplicateS3, .renameDAV] {
    #expect(action.root != other.root)
    #expect(action.rawValue != other.rawValue)
  }
  var p = Profile()
  p.kind = .s3
  p.readOnly = false
  p.localDisk = false
  #expect(p.allowsBatch(action))
  #expect(p.batchNameOperation == .duplicateS3)
  #expect(!action.acceptsVersion(Entry(name: "file", etag: "weak")))
  #expect(action.byteLimit * 4 <= Int64.max)
  p.readOnly = true
  #expect(!p.allowsBatch(action))
  p.readOnly = false
  p.localEdits = true
  #expect(p.usesLocalDisk && !p.allowsBatch(action))
  p.localEdits = false
  p.kind = .dav
  #expect(!p.allowsBatch(action))
}

@Test func s3RenameApprovalBindsOpaqueVersionHeadersAndTags() throws {
  func identity(_ version: String, title: String = "reviewed", tag: String = "blue") throws -> Data
  {
    let tags =
      "<Tagging><TagSet><Tag><Key>color</Key><Value>\(tag)</Value></Tag></TagSet></Tagging>"
    let attributes = try S3Metadata(fields: ["x-amz-meta-title": title], tags: Data(tags.utf8))
    return S3RenameRevision(version: version, attributes: attributes).identity
  }
  let approval = try identity("ABC")
  #expect(approval.count == 32)
  #expect(try identity("ABC") == approval)
  #expect(try identity("abc") != approval)
  #expect(try identity("ABC", tag: "navy") != approval)
  #expect(try identity("ABC", title: "revision") != approval)
}

#if DEBUG
  private struct S3RenameLab {
    let mode: String
    let root, base: URL
    let profile: Profile
    let names = ["A.bin", "B +#.txt", "Café.dat"]
    var refused: Bool {
      ["unversioned", "suspended", "deny-versioning", "deny-history", "deny-version"].contains(mode)
    }

    init(_ env: [String: String]) throws {
      var p = Profile()
      p.name = "S3 batch rename"
      p.kind = .s3
      p.id = try #require(env["MOUNTLY_RENAMES_ID"].flatMap(UUID.init))
      p.host = "127.0.0.1"
      p.port = try #require(env["MOUNTLY_RENAMES_PORT"].flatMap(Int.init))
      p.user = "fixture"
      p.bucket = "mountly-test"
      p.root = try #require(env["MOUNTLY_RENAMES_PREFIX"])
      try #require(UUID(uuidString: p.root) != nil)
      p.allowPlain = true
      p.readOnly = false
      p.localDisk = false
      profile = p
      mode = try #require(env["MOUNTLY_RENAMES_MODE"])
      try #require(mode.wholeMatch(of: /[a-z-]+/) != nil)
      root = URL(filePath: try #require(env["MOUNTLY_RENAMES_ROOT"]), directoryHint: .isDirectory)
      try #require(root.lastPathComponent.hasPrefix("mountly-s3-renames-"))
      base = root.appending(path: "receipts", directoryHint: .isDirectory)
    }

    func apply(on storage: Storage) async throws {
      let folder = try await BatchNameFolder.open(storage, path: mode, operation: .renameS3)
      try #require(folder.files.map(\.name) == names)
      var rule = BatchNameFolder.Rule()
      rule.prefix = "2026-"
      rule.suffix = "-v2"
      let selected = Set(folder.files.indices)
      await #expect(throws: Failure.self) {
        try await folder.preview(selected, rule: rule, copyTo: "different")
      }
      let plan = try folder.preview(selected, rule: rule)
      if refused {
        await #expect(throws: Failure.self) { try await plan.review() }
        #expect(!FileManager.default.fileExists(atPath: base.path))
        return
      }
      let review = try await plan.review()
      try #require(review.revisions?.count == 3)
      try Data().write(to: root.appending(path: "reviewed"), options: .withoutOverwriting)
      let counts = Mutex([String: Int]())
      try await storage.observeWriteStages { point in
        guard point == "s3RenameCopied" || point == "s3RenameDeleted" else { return }
        let second = counts.withLock { counts in
          counts[point, default: 0] += 1
          return counts[point] == 2
        }
        guard second else { return }
        if (mode == "crash-copy" && point == "s3RenameCopied")
          || (mode == "crash-marker" && point == "s3RenameDeleted")
        {
          do {
            try Data(point.utf8).write(
              to: root.appending(path: "stopped"), options: .withoutOverwriting)
          } catch { Darwin._exit(94) }
          Darwin._exit(93)
        }
        if point == "s3RenameCopied" && mode == "reset" { storage.resetSession() }
      }
      let result: BatchNameReview.Result
      do {
        result = try await Task {
          try await review.execute(base: base) { count in
            if count == 1 && (mode == "cancel" || mode == "resume-tags") {
              withUnsafeCurrentTask { $0?.cancel() }
            }
          }
        }.value
      } catch let failure as Failure where mode == "stale-version" && failure.status == 412 {
        return
      }
      await #expect(throws: Failure.self) { try await review.execute(base: base) }
      let record = result.record
      if mode == "good" {
        try #require(record.complete && result.interruption == nil, "\(result.interruption ?? "")")
      } else if mode.hasPrefix("stale-") {
        #expect(record.confirmed == 0 && record.uncertain == nil && result.interruption != nil)
      } else if mode == "cancel" || mode == "resume-tags" {
        #expect(record.confirmed == 1 && record.uncertain == nil && record.unattempted == 2)
      } else {
        try #require(
          record.confirmed == 1 && record.uncertain == 1 && record.unattempted == 1
            && result.interruption != nil, "\(mode) \(result.interruption ?? "")")
      }
      #expect(storage.activeReservations == 0)
    }

    func reopen(on storage: Storage) async throws {
      let page = try await BatchReceipts.history(profile.id, index: 0, base: base)
      if refused || (mode == "stale-version" && page.records.isEmpty) {
        #expect(page.total == 0)
        return
      }
      try #require(page.total == 1)
      let first = try #require(page.records.first)
      await #expect(throws: Failure.self) {
        try await BatchNameRecord.load(first, profile: profile, base: base, operation: .duplicateS3)
      }
      let record = try await BatchNameRecord.load(
        first, profile: profile, base: base, operation: .renameS3)
      try #require(record.directory == mode && record.header.revisions?.count == names.count)
      if mode == "good" {
        #expect(record.complete && !record.canContinue)
        return
      }
      if mode.hasPrefix("stale-") {
        #expect(record.unattempted == 3 && record.uncertain == nil)
        await #expect(throws: Failure.self) { try await record.remaining(on: storage).review() }
        return
      }
      if record.uncertain == 1 {
        let location = try await LocalCopyFolder.inspect(root)
        let output = root.appending(path: "reviewed.bin")
        if mode == "backup-changed" {
          await #expect(throws: (any Error).self) {
            try await record.saveOriginal(to: output, in: location)
          }
          #expect(!FileManager.default.fileExists(atPath: output.path))
          return
        }
        try await record.saveOriginal(to: output, in: location)
        #expect(try Data(contentsOf: output) == Data("reviewed bytes".utf8))
        await #expect(throws: (any Error).self) {
          try await record.saveOriginal(to: output, in: location)
        }
      }
      if mode.hasPrefix("crash-") {
        #expect(record.confirmed == 1 && record.uncertain == 1 && !record.canContinue)
        #expect(record.outcome(2) == .missing)
        await #expect(throws: Failure.self) { try await record.remaining(on: storage) }
        return
      }
      if mode == "resume-tags" {
        await #expect(throws: Failure.self) { try await record.remaining(on: storage).review() }
        return
      }
      guard mode == "lost" || mode == "cancel" else { return }
      if mode == "lost" {
        #expect(try await record.observe(on: storage) == .renamed)
      }
      let plan = try await record.remaining(on: storage)
      #expect(plan.operation == .renameS3 && plan.pairs.count == (mode == "lost" ? 1 : 2))
      let result = try await plan.review().execute(base: base)
      try #require(result.record.complete, "\(result.interruption ?? "")")
      await #expect(throws: Failure.self) { try await record.remaining(on: storage) }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RENAMES_PORT"] != nil))
  func s3BatchRenameLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let lab = try S3RenameLab(env)
    let storage = try Storage(Account(lab.profile, secret: "test-only"))
    if env["MOUNTLY_RENAMES_REOPEN"] == "1" {
      try await lab.reopen(on: storage)
    } else {
      try await lab.apply(on: storage)
    }
    storage.resetSession()
    _ = await storage.statistics()
  }
#endif
