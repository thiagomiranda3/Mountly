import Foundation
import Testing

@testable import MountCore

@Test func finderSaveWarningsKeepTheExactPathAndOtherFailures() throws {
  var warnings = FinderSaveWarnings()
  let name = "A/Café"
  let names = [name, "B/Café", name.decomposedStringWithCanonicalMapping, "A/café"]
  for (index, path) in names.enumerated() {
    #expect(warnings.record(path: path, issue: "issue \(index)") == true)
  }
  #expect(warnings.items.count == 4)
  #expect(warnings.issue == "issue 3")
  #expect(warnings.confirmed(path: "C/Café", started: .now + .seconds(1)) == false)
  #expect(warnings.confirmed(path: names[2], started: .now + .seconds(1)) == true)
  #expect(warnings.items.map(\.issue) == ["issue 3", "issue 1", "issue 0"])
  #expect(warnings.confirmed(path: names[3], started: .now + .seconds(1)) == true)
  #expect(warnings.issue == "issue 1")
  #expect(warnings.confirmed(path: names[1], started: .now + .seconds(1)) == true)
  #expect(warnings.issue == "issue 0")
  #expect(warnings.confirmed(path: name, started: .now + .seconds(1)) == true)
  #expect(warnings.issue == nil)
  #expect(warnings.items.isEmpty)
}

@Test func finderSaveWarningsDoNotLetLateReceiptsOrClicksClearANewerFailure() throws {
  var warnings = FinderSaveWarnings()
  let start = ContinuousClock.now
  let a = "A/Note"
  #expect(warnings.record(path: a, issue: "failure", now: start) == true)
  let old = try #require(warnings.items.first?.id)
  #expect(warnings.record(path: "B/Note", issue: "failure", now: start) == true)
  #expect(warnings.record(path: a, issue: "failure", now: start + .seconds(1)) == false)
  #expect(warnings.items.count == 2)
  #expect(warnings.dismiss(old) == false)
  #expect(warnings.confirmed(path: a, started: start) == false)
  #expect(warnings.confirmed(path: a, started: start + .seconds(1)) == false)
  #expect(warnings.record(path: a, issue: "failure", now: start + .seconds(2)) == true)
  #expect(warnings.record(path: a, issue: "recoverable", now: start + .seconds(2)) == true)
  #expect(warnings.issue == "recoverable")
  #expect(warnings.confirmed(path: a, started: start + .seconds(3)) == true)
  #expect(warnings.items.map(\.path) == ["B/Note"])
  #expect(warnings.record(path: "", issue: "unknown", now: start + .seconds(3)) == true)
  #expect(warnings.confirmed(path: "", started: .now + .seconds(1)) == false)
  let unknown = try #require(warnings.items.first?.id)
  #expect(warnings.dismiss(unknown) == true)
  #expect(warnings.issue == "failure")
}

@Test func finderSaveWarningsBoundMemoryAndKeepAnOverflowNoticeUntilReviewed() throws {
  var warnings = FinderSaveWarnings()
  for i in 0...FinderSaveWarnings.capacity {
    #expect(warnings.record(path: String(i), issue: "failure") == true)
  }
  let stale = try #require(warnings.overflow)
  for i in 0..<4096 {
    _ = warnings.record(path: "more/\(i)", issue: "failure")
  }
  #expect(warnings.items.count == FinderSaveWarnings.capacity)
  #expect(warnings.dismiss(stale) == false)
  #expect(warnings.confirmed(path: "0", started: .now + .seconds(1)) == false)
  for item in warnings.items {
    #expect(warnings.confirmed(path: item.path, started: .now + .seconds(1)) == true)
  }
  #expect(warnings.items.isEmpty)
  #expect(warnings.issue == FinderSaveWarnings.overflowMessage)
  let overflow = try #require(warnings.overflow)
  #expect(warnings.dismiss(overflow) == true)
  #expect(warnings.issue == nil)
}

@Test func finderSaveWarningsCoalesceBurstsByRecoveryAction() {
  var warnings = FinderSaveWarnings()
  var other = FinderSaveWarnings()
  let start = ContinuousClock.now
  var sent = 0
  let advice: [FinderSaveWarnings.Advice] = [.keepOriginal, .checkPending, .exportCopy]
  for index in 0..<1024 {
    let date = start + .milliseconds(index)
    if warnings.record(path: String(index), issue: "failure", now: date),
      warnings.shouldNotify(advice[index % advice.count], now: date)
    {
      sent += 1
    }
  }
  #expect(sent == 3)
  #expect(other.shouldNotify(.exportCopy, now: start) == true)
  #expect(warnings.shouldNotify(.keepOriginal, now: start + .seconds(2)) == true)
}

@Test func finderConflictsDoNotReplaceAnUploadOrAnAmbiguousRemoval() throws {
  let now = ContinuousClock.now
  let path = "Há arquivos/Before.bin"
  var warnings = FinderSaveWarnings()
  let actions: [FinderSaveWarnings.Operation] = [.move, .removalReview, .removal, .save]
  for operation in actions {
    #expect(warnings.record(path: path, issue: "warning", operation: operation, now: now) == true)
  }
  let snapshot = try #require(warnings.items.first { $0.operation == .removalReview })
  #expect(warnings.record(
      path: path, issue: snapshot.issue, operation: .removalReview, now: now + .seconds(1)) == false)
  #expect(warnings.dismiss(snapshot.id) == false)
  #expect(warnings.items.count == actions.count)
  #expect(warnings.confirmed(path: path, started: now + .seconds(2)) == true)
  #expect(warnings.items.map(\.operation) == [.removal, .removalReview, .move])
  #expect(warnings.confirmed(path: path, started: now + .seconds(3)) == false)
  #expect(warnings.shouldNotify(.checkVersion, now: now) == true)
  #expect(warnings.shouldNotify(.checkVersion, now: now + .seconds(1)) == false)
  #expect(warnings.shouldNotify(.checkTrash, now: now + .seconds(1)) == true)
  #expect(warnings.shouldNotify(.keepBoth, now: now + .seconds(1)) == true)
}

@Test func finderOnlyExplainsSpecificVersionRefusalsAsReviews() {
  #expect(FinderVersions.missing.requiresFinderReview)
  #expect(FinderVersions.changed.requiresFinderReview)
  #expect(!Failure(FinderVersions.missing.message, 412).requiresFinderReview)
  #expect(!Storage.deleteBlocked.requiresFinderReview)
}
