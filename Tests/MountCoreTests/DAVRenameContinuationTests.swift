import Foundation
import Testing

@testable import MountCore

@Test func batchReceiptLinksRemainOperationSpecific() {
  typealias Finish = BatchNameRecord.Finish
  let parent = UUID()
  let child = UUID()
  let old = Finish(id: parent, count: 3)
  let copy = Finish(id: parent, count: 3, successor: child)
  let move = Finish(id: parent, count: 3, renameSuccessor: child)
  let both = Finish(id: parent, count: 3, successor: child, renameSuccessor: child)
  for kind: BatchNameOperation in [.renameDAV, .duplicateS3, .duplicateDAV] {
    #expect(old.matches(kind))
    #expect(copy.matches(kind) == kind.duplicating)
    #expect(move.matches(kind) != kind.duplicating)
    #expect(!both.matches(kind))
  }
}

#if DEBUG
  extension DAVRenameLab {
    func verifyRemaining(_ row: BatchNameRecord, storage: Storage) async throws {
      try #require(row.canContinue && row.uncertain == 1 && row.unattempted == 1)
      try row.url.lastPathComponent.write(
        to: base.appending(path: "prior-id.txt"), atomically: true, encoding: .utf8)
      let path = server.appending(path: "resume")
      let file = path.appending(path: "C.dat")
      let alias = path.appending(path: "NEW-c.DAT")
      try Data("peer".utf8).write(to: alias, options: .withoutOverwriting)
      await #expect(throws: Failure.self) { _ = try await row.remaining(on: storage) }
      #expect(try Data(contentsOf: alias) == Data("peer".utf8))
      try FileManager.default.removeItem(at: alias)
      let original = try Data(contentsOf: file)
      let date = try #require(
        try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
      func replace(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: data)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      }
      try replace(Data(repeating: 67, count: original.count))
      let stale = try await row.remaining(on: storage)
      #expect(stale.pairs == [row.pairs[2]])
      await #expect(throws: Failure.self) { _ = try await stale.review() }
      try replace(original)
      print(
        "PASS rename continuation refused an alias, same size, name, date and ETag with changed bytes"
      )
    }
  }
#endif

#if DEBUG
  extension DAVRenameLab {
    private func prior() async throws -> BatchNameRecord {
      let id = try String(contentsOf: base.appending(path: "prior-id.txt"), encoding: .utf8)
      var index = 0
      while true {
        let page = try await BatchReceipts.history(profile.profile.id, index: index, base: journal)
        if let summary = page.records.first(where: { $0.id.lastPathComponent == id }) {
          return try await BatchNameRecord.load(summary, profile: profile.profile, base: journal)
        }
        guard page.last < page.total else { throw BatchReceipts.damaged }
        index += 1
      }
    }

    func continueRename(_ phase: String) async throws {
      let record = try await prior()
      let storage = try Storage(profile)
      try #require(record.directory == "resume" && record.uncertain == 1)
      if phase == "check" {
        try #require(record.continued && !record.canContinue)
        let next = try await record.continuation(profile: storage.profile)
        try #require(next.complete && next.pairs == [record.pairs[2]])
        #expect(record.finish?.successor == nil)
        #expect(record.finish?.renameSuccessor == next.header.id)
        await #expect(throws: Failure.self) { _ = try await record.remaining(on: storage) }
        let folder = try await LocalCopyFolder.inspect(base)
        let output = base.appending(path: "after-resume.bin")
        try await record.saveOriginal(to: output, in: folder)
        #expect(try Data(contentsOf: output) == Data("unsafe to lose\n".utf8))
        print(
          "PASS linked only C.dat across process restarts, no retry and B.txt still recoverable")
        return
      }
      try #require(["one", "A", "B"].contains(phase))
      let selection = try await record.remaining(on: storage)
      try #require(selection.operation == .renameDAV && selection.pairs == [record.pairs[2]])
      let first = try await selection.review()
      let other = try await selection.review()
      if phase != "one" {
        let ready = base.appending(path: "ready-" + phase)
        try Data().write(to: ready, options: .withoutOverwriting)
        let go = base.appending(path: "start-both")
        let limit = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: go.path) {
          try #require(ContinuousClock.now < limit)
          try await Task.sleep(for: .milliseconds(5))
        }
      }
      let result: BatchNameReview.Result
      do {
        result = try await first.execute(base: journal)
      } catch is Failure where phase != "one" {
        print("PASS competing process declined continuation", phase)
        return
      }
      try #require(result.record.complete && result.interruption == nil)
      try Data().write(to: base.appending(path: "winner-" + phase), options: .withoutOverwriting)
      await #expect(throws: Failure.self) { _ = try await other.execute(base: journal) }
      await #expect(throws: Failure.self) { _ = try await record.remaining(on: storage) }
      print("PASS one reviewed MOVE in continuation", phase)
    }
  }
#endif
