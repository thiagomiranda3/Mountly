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
