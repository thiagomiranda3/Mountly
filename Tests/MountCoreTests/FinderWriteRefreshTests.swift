import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  // Only the injected blocking syscall runs on a Dispatch worker. A test
  // never blocks a Swift execution thread while waiting for a transfer.
  private final class RefreshGate: Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let calls = Mutex(0)
    private let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var count: Int { calls.withLock { $0 } }

    func perform() -> Bool {
      let first = calls.withLock {
        $0 += 1
        return $0 == 1
      }
      if !first { return true }
      started.continuation.yield()
      started.continuation.finish()
      _ = release.wait(timeout: .now() + 120)
      return false
    }

    func open() { release.signal() }

    func waitForStart() async {
      // Scheduling a task in a saturated test pool can take longer than
      // the entire refresh. Synchronize on the injected syscall itself.
      for await _ in started.stream { return }
    }

    func until(_ condition: () async -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(60)
      while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw Failure("Test refresh did not advance") }
        try await Task.sleep(for: .milliseconds(2))
      }
    }
  }

  @Test func finderRefreshQueuesOnePassForNewerWritesAndNoIdleWork() async throws {
    let gate = RefreshGate()
    defer { gate.open() }
    // This test controls the worker directly. The next test exercises a real timeout.
    let refresh = FinderWriteRefresh(limit: .seconds(90), operation: gate.perform)
    let first = Task { await refresh.run() }
    await gate.waitForStart()
    let group = (0..<64).map { _ in Task { await refresh.run() } }
    try await gate.until { await refresh.waitingCount == group.count }
    #expect(gate.count == 1)
    gate.open()
    #expect(await first.value == false)
    for next in group { #expect(await next.value == true) }
    #expect(gate.count == 2)
    #expect(await refresh.idle)
    #expect(await refresh.waitingCount == 0)
  }

  @Test func finderRefreshTimeoutBoundsWorkersAndRecoversOnceTheMountResponds() async throws {
    let gate = RefreshGate()
    defer { gate.open() }
    let refresh = FinderWriteRefresh(limit: .milliseconds(100), operation: gate.perform)
    let first = Task { await refresh.run() }
    await gate.waitForStart()
    let second = Task { await refresh.run() }
    #expect(await first.value == false)
    #expect(await second.value == false)
    for _ in 0..<128 { #expect(await refresh.run() == false) }
    #expect(gate.count == 1)
    #expect(await refresh.waitingCount == 0)
    let other = FinderWriteRefresh(limit: .seconds(60)) { true }
    #expect(await other.run())
    gate.open()
    try await gate.until { await refresh.idle }
    #expect(await refresh.run())
    #expect(await refresh.idle)
    #expect(gate.count == 2)
  }

  @Test func finderRefreshVerifiesTheDescriptorBeforeTouchingAReplacement() async throws {
    let root = FileManager.default.temporaryDirectory
    let point = root.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: point, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: point) }
    let url = try #require(URL(string: "http://127.0.0.1:41819/test/"))
    let volume = MountTable.Volume(
      first: -1, second: -1, owner: geteuid(), kind: "webdav", source: url.absoluteString, flags: 0)
    #expect(volume.webDAV(url, readOnly: false))
    #expect(!volume.webDAV(url, readOnly: true))
    let action = FinderWriteRefresh(point: point, source: url, volume: volume)
    #expect(await action.run() == false)
    try FileManager.default.removeItem(at: point)
    try FileManager.default.createSymbolicLink(at: point, withDestinationURL: root)
    #expect(await action.run() == false)
  }
#endif

@Test func finderRefreshWarningDoesNotReplaceAnUploadFailureOrTriggerARetry() throws {
  let path = "Folder/Report"
  func event(_ stage: UploadEvent.Stage, provisional: Bool = false) -> UploadEvent {
    UploadEvent(
      id: UUID(), path: path, stage: stage, provisional: provisional,
      confirmedBytes: 3_145_733, needsFinderRefresh: true)
  }
  let accepted = event(.confirmed)
  #expect(accepted.needsFinderRefresh)
  #expect(accepted.confirmedBytes == 3_145_733)
  #expect(accepted.recovery == nil)
  #expect(!event(.confirmed, provisional: true).needsFinderRefresh)
  #expect(!event(.failed("network")).needsFinderRefresh)
  var warnings = FinderSaveWarnings()
  let start = ContinuousClock.now
  #expect(warnings.record(path: path, issue: "save", operation: .save, now: start) == true)
  #expect(warnings.record(path: path, issue: "refresh", operation: .visibility, now: start) == true)
  #expect(
    warnings.record(path: path, issue: "refresh", operation: .visibility, now: start) == false)
  #expect(warnings.shouldNotify(.reconnect, now: start) == true)
  #expect(warnings.shouldNotify(.reconnect, now: start) == false)
  #expect(warnings.items.map(\.operation) == [.visibility, .save])
  #expect(warnings.confirmed(path: path, started: start + .seconds(1)) == true)
  #expect(warnings.items.map(\.operation) == [.visibility])
  #expect(warnings.shouldNotify(.exportCopy, now: start) == true)
}
