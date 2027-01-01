import Foundation
import Testing

@testable import MountCore

@Test func readActivityTracksOnlyDeliberateByteEvents() async throws {
  let meter = ReadActivity()
  let first = ContinuousClock.now
  #expect(meter.snapshot(now: first) == nil)
  var events = meter.events().makeAsyncIterator()
  meter.received("a", at: 0, count: 1024, now: first)
  #expect(await events.next() != nil)
  meter.received("a", at: 0, count: 1024, now: first + .seconds(1))
  #expect(await events.next() != nil)
  let sample = try #require(meter.snapshot(now: first + .seconds(1)))
  #expect(sample.items.count == 1)
  #expect(sample.total.bytes == 2048)
  #expect(sample.total.bytesPerSecond == 1024)
  #expect(sample.items[0].bytes == 2048)
  #expect(meter.snapshot(now: first + .seconds(3))?.total.bytesPerSecond == nil)
  #expect(meter.snapshot(now: first + .seconds(7)) == nil)
  meter.received("a", at: 100, count: 17, now: first + .seconds(8))
  #expect(meter.snapshot(now: first + .seconds(8))?.total.bytes == 17)
}

@Test func readActivityStaysBoundedAcrossConcurrentReaders() async throws {
  let meter = ReadActivity()
  let now = ContinuousClock.now
  await withTaskGroup(of: Void.self) { tasks in
    for job in 0..<16 {
      tasks.addTask {
        for i in 0..<100 {
          meter.received("\(job)/\(i)", at: 0, count: 64, now: now)
        }
      }
    }
  }
  let sample = try #require(meter.snapshot(now: now))
  #expect(sample.items.count == 8)
  #expect(sample.total.bytes == 102400)
  meter.received("x", at: -1, count: 42, now: now)
  meter.received("x", at: 0, count: -1, now: now)
  meter.received(String(repeating: "x", count: 5000), at: 0, count: 5, now: now)
  #expect(meter.snapshot(now: now)?.total.bytes == 102405)
  #expect(meter.snapshot(now: now)?.items.contains(where: { $0.path.hasPrefix("x") }) == false)
  // Two byte-distinct, canonically equivalent names are different remote keys.
  let names = ReadActivity()
  names.received("é", at: 5, count: 1, now: now)
  names.received("e\u{301}", at: 5, count: 2, now: now)
  #expect(names.snapshot(now: now)?.items.count == 2)
}

@Test func readActivityOnlyRetainsTheEightMostRecentPaths() throws {
  let meter = ReadActivity()
  let now = ContinuousClock.now
  for index in 0..<8 {
    meter.received(String(index), at: 2, count: 1, now: now)
  }
  meter.received("0", at: 3, count: 5, now: now)
  meter.received("8", at: 4, count: 6, now: now)
  let sample = try #require(meter.snapshot(now: now))
  #expect(sample.items.map { $0.path } == ["8", "0", "7", "6", "5", "4", "3", "2"])
  #expect(sample.items[1].bytes == 6)
  meter.retire(unlessNewerThan: now - .seconds(1))
  #expect(meter.snapshot(now: now)?.total.bytes == 19)
  meter.retire(unlessNewerThan: now)
  #expect(meter.snapshot(now: now) == nil)
}

#if DEBUG || MOUNTLY_BENCH
  @Test func readActivityReleasesCancelledObservers() async {
    let meter = ReadActivity()
    let stream = meter.events()
    #expect(meter.listenerCount == 1)
    let task = Task {
      for await _ in stream { if Task.isCancelled { return } }
    }
    task.cancel()
    await task.value
    #expect(meter.listenerCount == 0)
  }
#endif

@Test func lastReadIssueSurvivesIdleWithoutCountingAPartialCopyAsDone() async throws {
  let meter = ReadActivity()
  let moment = Date(timeIntervalSince1970: 500)
  meter.failed("gone.txt", error: CancellationError())
  meter.failed("other.txt", error: CocoaError(.userCancelled))
  #expect(meter.interruption == nil)
  meter.failed("private/parent/sample.bin", error: Failure("fixture", 412), date: moment)
  var stream = meter.events().makeAsyncIterator()
  #expect(await stream.next() != nil)
  let issue = try #require(meter.interruption)
  #expect(issue.cause == .changed && issue.filename == "sample.bin" && issue.date == moment)
  meter.failed("private/parent/sample.bin", error: Failure("fixture", 412), date: moment)
  #expect(meter.interruption?.id == issue.id)
  #expect(meter.snapshot() == nil)
  meter.received("new.bin", at: 0, count: 11)
  #expect(await stream.next() != nil)
  meter.retire(unlessNewerThan: .now + .seconds(7))
  #expect(await stream.next() != nil)
  #expect(meter.snapshot() == nil)
  #expect(meter.interruption?.id == issue.id)
  meter.failed("other/item.pdf", error: Failure("temporary", 503), date: moment)
  #expect(await stream.next() != nil)
  let latest = try #require(meter.interruption)
  #expect(latest.id != issue.id && latest.cause == .unavailable)
  meter.dismiss(issue.id)
  #expect(meter.interruption?.id == latest.id)
  meter.dismiss(latest.id)
  #expect(await stream.next() != nil)
  #expect(meter.interruption == nil)
  meter.failed(nil, error: Failure("denied", 403))
  #expect(meter.interruption?.cause == .access)
  #expect(meter.interruption?.filename == nil)
  meter.retire()
  #expect(meter.interruption == nil)
}

@Test func readIssueRedactsPathsAndBoundsTheList() throws {
  let meter = ReadActivity()
  meter.failed("area/item", error: StagingSpace.full)
  #expect(meter.interruption?.cause == .space)
  meter.failed("area/item", error: Failure("missing", 404))
  #expect(meter.interruption?.cause == .missing)
  meter.failed("bad\nname", error: Failure("bad reply", 502))
  #expect(meter.interruption?.filename == nil)
  #expect(meter.interruption?.cause == .unverified)
  meter.failed(
    String(repeating: "x", count: 5000), error: Failure("broken", 502, interrupted: true))
  #expect(meter.interruption?.filename == nil)
  #expect(meter.interruption?.cause == .unavailable)
  for i in 0..<500 { meter.failed("folder/\(i)", error: Failure("rejected", 401)) }
  #expect(meter.interruption?.filename == "499")
  #expect(meter.interruption?.cause == .access)
  let recent = meter.interruptions
  #expect(recent.count == ReadActivity.interruptionLimit + 1)
  let overflow = try #require(recent.last)
  #expect(overflow.cause == .earlier && overflow.filename == nil)
  #expect(!ReadActivity.Interruption.contains("folder/0", in: recent))
  #expect(ReadActivity.Interruption.contains("folder/499", in: recent))
  meter.failed("folder/500", error: Failure("test", 401))
  meter.dismiss(overflow.id)
  #expect(meter.interruptions.last?.cause == .earlier)
  #expect(meter.interruptions.count == recent.count)
  for issue in meter.interruptions { meter.dismiss(issue.id) }
  #expect(meter.interruptions.isEmpty)
}

@Test func readActivityPreparationIsBoundedAndSessionSpecific() async throws {
  let meter = ReadActivity()
  let epoch = meter.epoch
  let job = try #require(meter.beginPreparation("item", length: 2048, epoch: epoch))
  var events = meter.events().makeAsyncIterator()
  #expect(await events.next() != nil)
  meter.advancePreparation(job, to: .loading(500))
  meter.advancePreparation(job, to: .loading(100))
  meter.advancePreparation(job, to: .loading(2049))
  meter.advancePreparation(job, to: .verifying(0))
  #expect(meter.preparations.first?.phase == .loading(500))
  meter.retire(unlessNewerThan: .now + .seconds(100))
  #expect(meter.preparations.first?.phase == .loading(500))
  meter.advancePreparation(job, to: .loading(2048))
  meter.advancePreparation(job, to: .verifying(0))
  meter.advancePreparation(job, to: .verifying(0.75))
  meter.advancePreparation(job, to: .verifying(0.5))
  #expect(meter.preparations.first?.phase == .verifying(0.75))
  #expect(meter.snapshot() == nil)
  await withTaskGroup(of: Void.self) { tasks in
    for i in 0..<60 {
      tasks.addTask {
        let name = String(repeating: "X", count: 4100) + String(i)
        if let id = meter.beginPreparation(name, length: 100, epoch: epoch) {
          meter.advancePreparation(id, to: .loading(50))
        }
      }
    }
  }
  #expect(meter.preparations.count == 8)
  #expect(meter.preparations.dropFirst().allSatisfy { $0.path == nil })
  meter.retire()
  let newJob = try #require(meter.beginPreparation("item", length: 100, epoch: meter.epoch))
  #expect(meter.beginPreparation("late", length: 100, epoch: epoch) == nil)
  meter.endPreparation(job)
  meter.advancePreparation(job, to: .verifying(1))
  meter.received("late", at: 0, count: 2048, epoch: epoch)
  #expect(meter.snapshot() == nil)
  #expect(meter.preparations.count == 1 && meter.preparations.first?.id == newJob)
  meter.endPreparation(newJob)
  #expect(meter.preparations.isEmpty)
}

@Test func readIssueDoesNotDeduplicateAnAttributeFailureAsAContentFailure() throws {
  let meter = ReadActivity()
  let now = Date()
  let target = "Private/Ticket.txt"
  let stale = Failure("Test", 412)
  meter.failed(target, error: stale, date: now)
  let first = try #require(meter.interruption)
  #expect(!first.attributes)
  meter.failed(target, error: stale, date: now, attributes: true)
  let metadata = try #require(meter.interruption)
  #expect(metadata.attributes && metadata.id != first.id && metadata.matches(target))
  #expect(metadata.filename == "Ticket.txt" && !metadata.matches("Other/Ticket.txt"))
  meter.failed(target, error: stale, date: now, attributes: true)
  #expect(meter.interruption?.id == metadata.id)
  meter.dismiss(first.id)
  #expect(meter.interruption?.id == metadata.id)
  meter.retire()
  #expect(meter.interruption == nil)
}

@Test func readIssuesKeepExactNamesAndSeparateDataFromAttributes() throws {
  let meter = ReadActivity()
  let first = "Private/Caf\u{e9}.txt"
  let second = "Other/Caf\u{e9}.txt"
  let decomposed = "Private/Cafe\u{301}.txt"
  let now = Date()
  let cut = Failure("test-only", 503)
  meter.failed(first, error: cut, date: now)
  let original = try #require(meter.interruption)
  meter.failed(second, error: cut, date: now)
  let other = try #require(meter.interruption)
  meter.failed(first, error: cut, date: now)
  #expect(meter.interruptions.map(\.id) == [other.id, original.id])
  #expect(ReadActivity.Interruption.contains(first, in: meter.interruptions))
  #expect(ReadActivity.Interruption.contains(second, in: meter.interruptions))
  #expect(!ReadActivity.Interruption.contains(decomposed, in: meter.interruptions))
  #expect(!ReadActivity.Interruption.contains("Café.txt", in: meter.interruptions))
  meter.failed(first, error: cut, date: now, attributes: true)
  let attributes = try #require(meter.interruption)
  meter.failed(first, error: Failure("version", 412), date: now.addingTimeInterval(1))
  let replaced = try #require(meter.interruption)
  meter.dismiss(original.id)
  #expect(meter.interruptions.map(\.id) == [replaced.id, attributes.id, other.id])
  meter.dismiss(replaced.id)
  #expect(meter.interruptions.first?.attributes == true)
  #expect(ReadActivity.Interruption.contains(first, in: meter.interruptions))
  meter.dismiss(attributes.id)
  #expect(!ReadActivity.Interruption.contains(first, in: meter.interruptions))
  #expect(ReadActivity.Interruption.contains(second, in: meter.interruptions))
  meter.retire(unlessNewerThan: .now)
  #expect(meter.interruption?.id == other.id)
  meter.retire()
  #expect(meter.interruptions.isEmpty)
}

@Test func readIssuesSurviveConcurrentReportsAndDismissals() async throws {
  let meter = ReadActivity()
  let names = (0..<ReadActivity.interruptionLimit).map { "Photos/\($0).jpg" }
  let moment = Date()
  await withTaskGroup(of: Void.self) { group in
    for i in 0..<(names.count * 8) {
      let name = names[i % names.count]
      group.addTask { meter.failed(name, error: Failure("gone", 410), date: moment) }
    }
  }
  let observed = meter.interruptions
  #expect(observed.count == names.count)
  #expect(names.allSatisfy { ReadActivity.Interruption.contains($0, in: observed) })
  await withTaskGroup(of: Void.self) { group in
    for (i, item) in observed.enumerated() {
      group.addTask { meter.dismiss(item.id) }
      // Replace every second item. An old dismissal may race the new failure.
      if i.isMultiple(of: 2), let name = item.filename {
        group.addTask { meter.failed("Photos/" + name, error: Failure("new", 503), date: moment) }
      }
    }
  }
  let current = meter.interruptions
  #expect(current.count == names.count / 2)
  #expect(current.allSatisfy { $0.cause == .unavailable })
  #expect(Set(current.map(\.id)).isDisjoint(with: observed.map(\.id)))
}

@Test func readSessionResetCannotRetireTheFirstNewWarningWithTheOldQueue() async throws {
  var p = Profile()
  p.name = "Read sessions"
  p.kind = .demo
  let storage = try Storage(Account(p))
  let meter = storage.readActivity
  // A busy runner may take longer than the six-second display lifetime
  // to schedule the second callback. Only the queue ordering is real here.
  let now = ContinuousClock.now
  let old = meter.epoch
  let failure = Failure("connection", 503)
  meter.failed("previous.bin", error: failure)
  meter.received("previous.bin", at: 0, count: 41, epoch: old, now: now)
  // Run the transition while this callback still owns the serial volume
  // queue, as a transport operation can during wake-up. No sleeps or races
  // against wall time. A new read can already see the new generation.
  let observed = try await storage.onBatchNameQueue { _ -> (Bool, UInt64) in
    storage.resetSession()
    let cleared = meter.interruptions.isEmpty && meter.snapshot(now: now) == nil
    let current = meter.epoch
    meter.failed("fresh.bin", error: failure)
    meter.received("fresh.bin", at: 0, count: 17, epoch: current, now: now)
    meter.received("old-reply.bin", at: 0, count: 51, epoch: old, now: now)
    return (cleared, current)
  }
  // Cross the eviction barrier in the same queue.
  let remaining = try await storage.onBatchNameQueue { _ in
    (meter.interruptions.map(\.filename), meter.snapshot(now: now + .seconds(5))?.total.bytes)
  }
  #expect(observed.0)
  #expect(observed.1 != old)
  #expect(remaining.0 == ["fresh.bin"])
  #expect(remaining.1 == 17)
  #expect(meter.snapshot(now: now + .seconds(6)) == nil)
  #expect(meter.interruptions.map(\.filename) == ["fresh.bin"])
}

@Test func readActivityIgnoresLateDisconnectsAfterEjectEvenWithoutChangingGeneration() throws {
  var p = Profile()
  p.name = "Eject"
  p.kind = .demo
  let storage = try Storage(Account(p))
  let meter = storage.readActivity
  let old = storage.readStamp
  let failure = Failure("connection", 503)
  _ = try #require(meter.beginPreparation("old", length: 100, epoch: old.epoch))
  storage.stopReading()
  let current = storage.readStamp
  #expect(old.generation == current.generation)
  #expect(old.epoch != current.epoch)
  #expect(meter.preparations.isEmpty)
  meter.failed("current", error: failure, epoch: current.epoch)
  meter.failed("expired", error: failure, epoch: old.epoch)
  meter.failed("expired", error: failure, attributes: true, epoch: old.epoch)
  meter.received("expired", at: 0, count: 100, epoch: old.epoch)
  #expect(meter.interruptions.map(\.filename) == ["current"])
  #expect(meter.snapshot() == nil)
}

#if DEBUG || MOUNTLY_BENCH
  @Test func readActivityObserversCanInspectTheCompletedUpdate() throws {
    let meter = ReadActivity()
    let start = meter.epoch
    meter.observeRanges { [weak meter] _, _, _ in
      guard let meter else { return }
      meter.observeRanges(nil)
      meter.failed("noticed", error: Failure("probe", 412), epoch: meter.epoch)
    }
    meter.observeRequests { [weak meter] range in
      meter?.received("body", at: range.lowerBound, count: range.count, epoch: start)
    }
    for i: Int64 in 0..<4096 { meter.requested(i..<(i + 1)) }
    #expect(meter.snapshot()?.total.bytes == 4096)
    #expect(meter.interruption?.filename == "noticed")
  }
#endif
