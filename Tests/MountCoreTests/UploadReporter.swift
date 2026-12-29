import Foundation
import Synchronization
import Testing

@testable import MountCore

private func recorder(start: ContinuousClock.Instant = .now)
  -> (UploadReporter, @Sendable () -> [UploadSample])
{
  let events = Mutex([UploadSample]())
  return (
    UploadReporter(start: start) { sample in events.withLock { $0.append(sample) } },
    { events.withLock { $0 } }
  )
}

@Test func uploadReporterThrottlesLocalWorkAndRejectsLateSamples() throws {
  let start = ContinuousClock.now
  let (reporter, events) = recorder(start: start)
  let incoming = reporter.step(.receiving)
  for i in 0...10000 {
    incoming.update(Int64(i), of: nil, at: start + .milliseconds(i))
  }
  let samples = events()
  #expect(samples.count == 40)
  for (index, tick) in samples.enumerated() {
    #expect(tick == .preparing(.init(phase: .receiving, bytes: Int64(index + 1) * 250, total: nil)))
  }
  let check = reporter.step(.checkingSnapshot)
  check.update(2500, of: 10000, at: start + .seconds(11))
  check.update(2500, of: 10000, at: start + .seconds(12))
  check.update(10, of: 10000, at: start + .seconds(13))
  incoming.update(11000, of: nil, at: start + .seconds(14))
  check.update(11234, of: 10000, at: start + .seconds(15))
  let send = reporter.sender(size: 10000)
  for bytes in [0, 100, 90, 100, -1, 12000, 10000, 10000] { send(Int64(bytes)) }
  check.update(10000, of: 10000, at: start + .seconds(20))
  let tail = Array(events().dropFirst(samples.count))
  #expect(
    tail == [
      .preparing(.init(phase: .checkingSnapshot, bytes: 2500, total: 10000)),
      .sending(0, 10000), .sending(100, 10000), .sending(10000, 10000),
    ])
  print("PASS 10001 input samples in 10 simulated seconds, 40 local updates, no late samples")
}

@Test func uploadReporterFastLocalWorkAndZeroByteFile() throws {
  let start = ContinuousClock.now
  let (reporter, events) = recorder(start: start)
  reporter.step(.saving).update(123, of: 123, at: start + .milliseconds(100))
  reporter.step(.checkingSource).update(123, of: 123, at: start + .milliseconds(190))
  reporter.step(.checkingDestination).update(0, of: nil, at: start + .milliseconds(249))
  #expect(events().isEmpty)
  let empty = reporter.sender(size: 0)
  empty(0)
  empty(0)
  #expect(events() == [.sending(0, 0)])
}

@Test func uploadReporterFollowsActualWriterAndPrivateCopy() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  var profile = Profile()
  profile.kind = .s3
  profile.name = "Progress"
  profile.bucket = "mountly-test"
  let job = try Journal(profile: profile, path: "new.bin", size: nil, version: "", base: root)
  let (stream, receiving) = recorder(start: .now - .seconds(1))
  let writer = try JournalWriter(job, progress: stream.step(.receiving))
  let bytes = Data(repeating: 37, count: 10101)
  try writer.write(contentsOf: bytes)
  try writer.finish()
  #expect(receiving() == [.preparing(.init(phase: .receiving, bytes: 10101, total: nil))])
  let (copy, snapshot) = recorder(start: .now - .seconds(1))
  let frozen = try UploadSnapshot(job.file, directory: root, allowClone: false, progress: copy)
  #expect(frozen.digest == (try fileDigest(job.file)))
  #expect(
    snapshot().first == .preparing(.init(phase: .copyingSnapshot, bytes: 10101, total: 10101)))
  #expect(
    snapshot().allSatisfy {
      if case .preparing = $0 { return true }
      return false
    })
}

@Test func uploadReporterSeparatesReadbackFromBodyAndRejectsLateSenders() throws {
  let events = Mutex([UploadSample]())
  let report = UploadReporter(detailed: true) { sample in events.withLock { $0.append(sample) } }
  let size: Int64 = 12_000
  let step = report.step(.copyingSnapshot)
  step.update(0, of: size)
  report.step(.checkingSnapshot).update(0, of: size)
  step.update(size, of: size)
  let send = report.sender(size: size)
  report.reading(0, of: size)
  send(0)
  report.reading(0, of: size)
  send(size)
  let start = ContinuousClock.now
  for i in 0...10_000 {
    report.reading(Int64(i), of: size, at: start + .milliseconds(i))
  }
  report.reading(11_000, of: 11_000, at: start + .seconds(11))
  report.reading(size + 1, of: size, at: start + .seconds(12))
  report.reading(size, of: size, at: start + .milliseconds(10_001))
  report.reading(size, of: size, at: start + .seconds(13))
  report.sender(size: size * 2)(size + 1)
  let expected: [UploadSample] =
    [
      .preparing(.init(phase: .copyingSnapshot, bytes: 0, total: size)),
      .preparing(.init(phase: .checkingSnapshot, bytes: 0, total: size)),
      .sending(0, size), .sending(size, size),
    ] + (0...40).map { .reading(Int64($0 * 250), size) } + [.reading(size, size)]
  #expect(events.withLock { $0 } == expected)
}

// A slow CI worker can release the main actor more than five seconds
// after a delivery. Check the deadline with explicit monotonic instants.
@Test func reviewProgressSpacingUsesActualDeliveryTime() {
  var state = LatestUpdate<Int>.State()
  let first = DispatchTime(uptimeNanoseconds: 123)
  let initial = state.submit(0)
  #expect(initial.schedule && initial.next == nil)
  #expect(state.take(closing: false, spacing: 5000, now: first) == 0)
  let pending = state.submit(1)
  #expect(pending.schedule && pending.next == first + .seconds(5))
  let newer = state.submit(2)
  #expect(!newer.schedule && newer.next == pending.next)
  let late = first + .seconds(13)
  #expect(state.take(closing: false, spacing: 5000, now: late) == 2)
  let next = state.submit(3)
  #expect(next.schedule && next.next == late + .seconds(5))
  #expect(state.take(closing: true, spacing: 5000, now: late) == 3)
  #expect(!state.submit(4).schedule)
  #expect(state.take(closing: false, spacing: 5000, now: late + .seconds(5)) == nil)
}

@Test @MainActor func reviewProgressSpacingFlushesLatestSampleOnly() async {
  let events = Mutex([Int]())
  let updates = LatestUpdate<Int>(spacingMS: 5000) { value in events.withLock { $0.append(value) } }
  updates.submit(0)
  await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
  // Keep the actor until finish. A scheduled callback cannot run before
  // the synchronous flush, even if the burst spans the whole interval.
  for i in 1...100_000 { updates.submit(i) }
  #expect(events.withLock { $0 } == [0])
  updates.finish()
  updates.submit(100_001)
  updates.finish()
  await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
  #expect(events.withLock { $0 } == [0, 100_000])
}
