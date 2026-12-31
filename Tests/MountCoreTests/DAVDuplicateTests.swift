import Foundation
import Testing

@testable import MountCore

private func davCopyAccount(port: Int = 3099, id: UUID = UUID()) -> Account {
  var profile = Profile()
  profile.id = id
  profile.name = "DAV copy test"
  profile.host = "127.0.0.1"
  profile.user = "fixture"
  profile.kind = .dav
  profile.allowPlain = true
  profile.port = port
  profile.readOnly = false
  profile.localDisk = false
  return Account(profile, secret: "test-only")
}

@Test func davDuplicateIsAnExplicitNetworkOperation() throws {
  let storage = try Storage(davCopyAccount())
  let profile = storage.profile
  #expect(profile.allowsBatch(.renameDAV))
  #expect(profile.allowsBatch(.duplicateDAV))
  #expect(!profile.allowsBatch(.duplicateS3))
  #expect(BatchNameOperation.renameDAV.rawValue == 1)
  #expect(BatchNameOperation.duplicateS3.rawValue == 2)
  #expect(BatchNameOperation.duplicateDAV.rawValue == 3)
  #expect(BatchNameOperation.duplicateDAV.root != BatchNameOperation.renameDAV.root)
  #expect(BatchNameOperation.duplicateDAV.root != BatchNameOperation.duplicateS3.root)
  let entries = [
    Entry(name: "original.bin", size: 9, etag: "\"valid\""),
    Entry(name: "empty-tag", etag: "\"\""), Entry(name: "weak", etag: "W/\"old\""),
    Entry(name: "collection", directory: true), Entry(name: ".hidden", etag: "\"private\""),
  ]
  let session = storage.currentSession
  let old = try BatchNameFolder(storage, path: "a", session: session, entries: entries)
  #expect(old.operation == .renameDAV)
  let folder = try BatchNameFolder(
    storage, path: "a", session: session,
    entries: entries, operation: .duplicateDAV)
  #expect(folder.files.map(\.name) == ["original.bin"])
  #expect(throws: Failure.self) {
    _ = try BatchNameFolder(
      storage, path: "a", session: session, entries: entries, operation: .duplicateS3)
  }
  let limit = Int64.max / 3
  let large = try BatchNameFolder(
    storage, path: "a", session: session,
    entries: [
      Entry(name: "a", size: limit, etag: "\"a\""),
      Entry(name: "b", size: 1, etag: "\"b\""),
      Entry(name: "c", size: Int64.max, etag: "\"c\""),
    ], operation: .duplicateDAV)
  var names = BatchNameFolder.Rule()
  names.prefix = "safe-"
  #expect(try large.preview([0], rule: names).bytes == limit)
  #expect(throws: Failure.self) { _ = try large.preview([0, 1], rule: names) }
  #expect(throws: Failure.self) { _ = try large.preview([2], rule: names) }
  for option in 0..<3 {
    var changed = profile
    switch option {
    case 0: changed.readOnly = true
    case 1:
      changed.localEdits = true
      #expect(changed.usesLocalDisk)
    default: changed.kind = .sftp
    }
    #expect(!changed.allowsBatch(.duplicateDAV))
  }
}

#if DEBUG
  private struct DAVCopyLab {
    let account: Account
    let base: URL

    init() throws {
      let env = ProcessInfo.processInfo.environment
      let port = try #require(env["MOUNTLY_DAV_DUPLICATE_PORT"].flatMap(Int.init))
      let id = try #require(env["MOUNTLY_DAV_DUPLICATE_ID"].flatMap(UUID.init))
      let path = try #require(env["MOUNTLY_DAV_DUPLICATE_ROOT"])
      let root = URL(filePath: path, directoryHint: .isDirectory)
      try #require(root.lastPathComponent.hasPrefix("mountly-dav-copy-"))
      base = root.appending(path: "history", directoryHint: .isDirectory)
      account = davCopyAccount(port: port, id: id)
    }

    func approval(_ path: String, on storage: Storage) async throws -> BatchNameReview {
      let folder = try await BatchNameFolder.open(storage, path: path, operation: .duplicateDAV)
      try #require(folder.files.count == 3)
      var rule = BatchNameFolder.Rule()
      rule.prefix = "copy-"
      let plan = try folder.preview(Set(folder.files.indices), rule: rule)
      try #require(plan.operation == .duplicateDAV)
      return try await plan.review()
    }

    func exercise() async throws {
      let storage = try Storage(account)
      for mode in [
        "good", "lost", "occupied", "swapped", "corrupt", "changed", "alias",
        "early", "multistatus", "empty", "locked", "same", "cancel",
      ] {
        let review = try await approval(mode, on: storage)
        let result: BatchNameReview.Result
        if mode == "cancel" {
          result = try await Task {
            try await review.execute(base: base) { done in
              if done == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
          }.value
        } else {
          result = try await review.execute(base: base)
        }
        let record = result.record
        try #require(record.header.format == .duplicateDAV)
        #expect(storage.activeReservations == 0)
        print(
          "DAV DUPLICATE", mode, record.confirmed, record.uncertain ?? -1,
          result.interruption ?? "ok")
        switch mode {
        case "good":
          #expect(record.complete && result.interruption == nil)
        case "locked", "same":
          #expect(record.confirmed == 0 && record.uncertain == nil && record.unattempted == 3)
        case "cancel":
          #expect(record.confirmed == 1 && record.uncertain == nil && record.unattempted == 2)
          return
        default:
          #expect(
            record.confirmed == 1 && record.uncertain == 1 && record.unattempted == 1, "\(mode)")
          #expect(record.canContinue && result.interruption != nil)
        }
        await #expect(throws: Failure.self) { try await review.execute(base: base) }
      }
    }

    func reopen() async throws {
      let storage = try Storage(account)
      var index = 0
      var lost: BatchNameRecord?
      var count = 0
      while true {
        let page = try await BatchReceipts.history(account.profile.id, index: index, base: base)
        for row in page.records {
          await #expect(throws: Failure.self) {
            try await BatchNameRecord.load(
              row, profile: account.profile, base: base, operation: .renameDAV)
          }
          let record = try await BatchNameRecord.load(
            row, profile: account.profile, base: base, operation: .duplicateDAV)
          count += 1
          guard record.uncertain != nil else { continue }
          let observation = try await record.observe(on: storage)
          switch record.directory {
          case "lost":
            lost = record
            #expect(observation == .duplicated)
          case "multistatus": #expect(observation == .duplicated)
          case "early": #expect(observation == .original)
          default: #expect(observation == .inconclusive, "\(record.directory)")
          }
        }
        if page.last >= page.total { break }
        index += 1
      }
      #expect(count == 13)
      let interrupted = try #require(lost)
      let pending = try await interrupted.remaining(on: storage)
      try #require(pending.operation == .duplicateDAV && pending.pairs.count == 1)
      #expect(pending.pairs[0].from.name == "C.dat")
      let approval = try await pending.review()
      let follow = try await approval.execute(base: base)
      #expect(follow.record.complete && follow.record.confirmed == 1)
      await #expect(throws: Failure.self) { try await interrupted.remaining(on: storage) }
      print("PASS independent WebDAV history, both digests, one reviewed continuation")
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DAV_DUPLICATE_PORT"] != nil))
  func davDuplicateLaboratory() async throws {
    let lab = try DAVCopyLab()
    if ProcessInfo.processInfo.environment["MOUNTLY_DAV_DUPLICATE_REOPEN"] != nil {
      try await lab.reopen()
    } else {
      try await lab.exercise()
    }
  }
#endif
