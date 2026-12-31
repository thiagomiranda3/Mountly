import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

private enum BatchDigestChange: CaseIterable, Sendable {
  case resume, recheck, cancelReuse, cancelFinal, changedPlan, newFile, changedSession

  var pass: Int {
    switch self {
    case .recheck, .cancelFinal, .newFile: 2
    default: 1
    }
  }
}

@Test(.serialized, arguments: BatchDigestChange.allCases)
private func batchDigestUsesOneUninterruptedPassPerProof(_ change: BatchDigestChange) async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  let storage = try Storage(Account(sample.profile, secret: "unused"))
  let original = Data(repeating: 3, count: (2 << 20) + 53)
  let replacement = Data(repeating: 8, count: original.count)
  let entry = Entry(name: "nested.bin", size: Int64(original.count), etag: "\"v1\"")
  let relative = "photos/" + entry.name
  var plan = FolderSnapshot()
  plan.identity = Data(repeating: 23, count: 32)
  plan.bytes = entry.size
  plan.directories.append("photos")
  plan.files = [.init(relative: relative, entry: entry)]
  let item: URL
  let receipt: URL
  do {
    let batch = try FolderCopy(sample.destination, plan: plan)
    item = batch.tree.appending(path: relative)
    receipt = batch.root.appending(path: "progress")
    try original.write(to: item, options: .withoutOverwriting)
    try batch.record(0, Data(SHA256.hash(data: original)))
    try batch.flush()
  }
  let retained = try Data(contentsOf: receipt)
  let control = DownloadControl()
  let passes = Mutex(0)
  let observed = Mutex([UInt64]())
  let progress = Mutex([Int64]())
  control.observePhases { [weak control] phase in
    guard case .checkingLocal(let checked, _) = phase else { return }
    if checked == 0 { passes.withLock { $0 += 1 } }
    guard checked == 1 << 20, passes.withLock({ $0 }) == change.pass else { return }
    switch change {
    case .cancelReuse, .cancelFinal: control?.cancel()
    case .resume, .recheck, .changedPlan:
      control?.pause()
      control?.resume()
    case .changedSession: storage.resetSession()
    case .newFile:
      do { try replacement.write(to: item, options: .atomic) } catch { Issue.record(error) }
    }
  }
  func run() async throws {
    try await storage.downloadBatch(
      plan, to: sample.destination, control: control, approval: nil,
      session: storage.sessionGeneration,
      reviewedAt: 0,
      confirmPlan: { sequence in
        observed.withLock { $0.append(sequence) }
        if change == .changedPlan { throw FolderCopy.conflict("remote") }
      }, progress: { done, _ in progress.withLock { $0.append(done) } })
  }
  if change == .resume || change == .recheck {
    try await run()
    #expect(passes.withLock { $0 } == 3)
    #expect(observed.withLock { $0 } == (change == .resume ? [1, 1] : [1]))
    #expect(progress.withLock { $0 } == [0, entry.size])
    #expect(try Data(contentsOf: sample.destination.appending(path: relative)) == original)
  } else {
    if change == .cancelFinal || change == .cancelReuse {
      await #expect(throws: CancellationError.self) { try await run() }
    } else {
      await #expect(throws: Failure.self) { try await run() }
    }
    #expect(!FileManager.default.fileExists(atPath: sample.destination.path))
    #expect(try Data(contentsOf: item) == (change == .newFile ? replacement : original))
    #expect(try Data(contentsOf: receipt) == retained)
    #expect(passes.withLock { $0 } == change.pass)
  }
  #expect(await storage.statistics().requests == 0)
}
