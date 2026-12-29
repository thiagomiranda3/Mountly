import Foundation
import Testing

@testable import MountCore

@Test func queuedWriteCannotBorrowTheTokenOfALaterDeletion() throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let queue = try DraftQueue(root)
  let path = "Invoice.txt"
  let saved = DiskEvents.Batch(writes: [path], touched: [path])
  let receipt = try #require(try queue.registerEvents(saved))
  let token = try #require(receipt[path])
  let deletion = try #require(try queue.registerEvents(.init(touched: [path])))
  #expect(deletion.isEmpty)
  let kept = try #require(queue.paths[path])
  #expect(kept != token)
  try queue.confirmed(path, event: token)
  #expect(queue.paths[path] == kept)
  #expect(try DraftQueue(root).paths[path] == kept)
  let next = try #require(try queue.registerEvents(saved)?[path])
  #expect(next != kept && next != token)
  try queue.confirmed(path, event: kept)
  #expect(queue.paths[path] == next)
  try queue.confirmed(path, event: next)
  #expect(queue.paths.isEmpty)
  #expect(try queue.registerEvents(nil) == nil)
  #expect(try queue.registerEvents(saved) == nil)
  #expect(queue.needsReview && queue.paths[path] != nil)
}

@Test func concurrentDraftNotificationsNeverNominateANonWrite() async throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let queue = try DraftQueue(root)
  let paths = ["First", "Second", "Third"]
  let receipts = try await withThrowingTaskGroup(of: [String: UUID].self) { group in
    for i in 0..<60 {
      let path = paths[i % paths.count]
      group.addTask {
        let writes: Set<String> = i.isMultiple(of: 2) ? [path] : []
        let events = try #require(try queue.registerEvents(.init(writes: writes, touched: [path])))
        #expect(Set(events.keys) == writes)
        return events
      }
    }
    var all = [UUID]()
    for try await batch in group { all.append(contentsOf: batch.values) }
    return all
  }
  #expect(Set(receipts).count == 30)
  #expect(Set(queue.paths.keys) == Set(paths))
  #expect(try DraftQueue(root).paths == queue.paths)
  #expect(!queue.needsReview)
}

@Test func digestStopsAtTheObservedLengthAndRejectsAShortRead() throws {
  let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let body = Data(repeating: 77, count: (1 << 20) + 31)
  try body.write(to: url, options: .withoutOverwriting)
  defer { try? FileManager.default.removeItem(at: url) }
  let writer = try FileHandle(forWritingTo: url)
  defer { try? writer.close() }
  for length in [body.count * 2, 0] {
    var opened = false
    #expect(throws: Failure.self) {
      try fileDigest(url) { _ in
        if !opened {
          opened = true
          try writer.truncate(atOffset: UInt64(length))
          try writer.synchronize()
        }
        return true
      }
    }
    #expect(opened)
    #expect(try writer.seekToEnd() == UInt64(length))
  }
  #expect(try fileDigest(url).count == 32)
}
