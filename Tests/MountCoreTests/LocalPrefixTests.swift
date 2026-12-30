import Foundation
import Synchronization
import Testing

@testable import MountCore

private enum LocalPause: CaseIterable, Sendable {
  case resume, cancel, cancelTask, cancelAtBoundary, sourceChanged, targetChanged, lateWriter,
    fastPause, lostSession
}

@Test(.serialized, arguments: LocalPause.allCases)
private func localPrefixRechecksBeforeTrimmingTail(_ action: LocalPause) async throws {
  let f = try PartialCopyFixture()
  defer { f.finish() }
  let saved = 3 << 20
  let entry = Entry(name: "remote", size: Int64(saved + 128), etag: "\"original\"")
  let block = Data(repeating: 7, count: saved)
  let tail = Data("last unconfirmed bytes".utf8)
  do {
    let writer = try await CopyCheckpoint(
      profile: f.profile, path: entry.name, entry: entry, destination: f.destination)
    try writer.append(block)
    try writer.save()
    try writer.append(tail)
  }
  let receipt = try Data(contentsOf: f.metadata)
  let control = DownloadControl()
  let checks = Mutex(0)
  let phases = Mutex([CopyPhase]())
  let (stream, gate) = AsyncStream<Void>.makeStream()
  control.observePhases { [weak control] phase in
    phases.withLock { $0.append(phase) }
    guard case .checkingLocal(1 << 20, _) = phase else { return }
    if action != .lostSession && action != .cancelAtBoundary {
      control?.pause()
      if action == .fastPause { control?.resume() }
    }
    gate.yield()
  }
  let job = Task {
    defer { gate.finish() }
    let copy = try await CopyCheckpoint(
      profile: f.profile, path: entry.name, entry: entry, destination: f.destination,
      control: control,
      revalidate: {
        checks.withLock { $0 += 1 }
        if action == .sourceChanged { throw Failure("different version", 412) }
      },
      checkTarget: {
        if action == .cancelAtBoundary { control.cancel() }
        if action == .targetChanged || action == .lostSession { throw CopyNode.changed }
      })
    return copy.offset
  }
  defer { control.cancel() }
  var next = stream.makeAsyncIterator()
  try #require(await next.next() != nil)
  var expected = block + tail
  if ![.fastPause, .lostSession, .cancelAtBoundary].contains(action) {
    #expect(control.suspended)
    #expect(try Data(contentsOf: f.content) == expected)
    #expect(try Data(contentsOf: f.metadata) == receipt)
    #expect(phases.withLock { $0.count } == 2)
    switch action {
    case .cancel: control.cancel()
    case .cancelTask: job.cancel()
    case .lateWriter:
      let changed = Data("other writer".utf8)
      try changed.write(to: f.content, options: .atomic)
      expected = changed
      control.resume()
    default: control.resume()
    }
  }
  switch action {
  case .resume, .fastPause:
    #expect(try await job.value == saved)
    expected = block
  case .cancel, .cancelTask, .cancelAtBoundary:
    await #expect(throws: CancellationError.self) { try await job.value }
  default:
    await #expect(throws: Failure.self) { try await job.value }
  }
  let observed = phases.withLock { $0 }
  #expect(observed.first == .checkingLocal(checked: 0, saved: Int64(saved)))
  #expect(observed.last == .transferring)
  #expect(
    checks.withLock { $0 }
      == ([.cancel, .cancelTask, .cancelAtBoundary, .lostSession].contains(action) ? 0 : 1))
  #expect(try Data(contentsOf: f.content) == expected)
  #expect(try Data(contentsOf: f.metadata) == receipt)
  #expect(!FileManager.default.fileExists(atPath: f.destination.path))
}
