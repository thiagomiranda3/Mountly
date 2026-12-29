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
