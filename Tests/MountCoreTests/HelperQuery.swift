import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test func helperQueryCancellationReapsAnUnresponsiveReadAndAllowsRetry() async throws {
  // Measure the worker and its caller without competing for a turn behind
  // hundreds of unrelated Swift Testing jobs. Never run the child on this queue.
  let observer = DispatchQueue(label: "Mountly.test.helper-observer")
  try await withTaskExecutorPreference(observer) {
    try await exerciseHelperCancellation(observer: observer)
  }
}

private func exerciseHelperCancellation(observer: DispatchQueue) async throws {
  let marker = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: marker) }
  let queue = DispatchQueue(label: "Mountly.test.local-helper")
  let returned = Mutex<ContinuousClock.Instant?>(nil)
  let request = Task(executorPreference: observer) {
    try await RecoveryIO.readCopy(on: queue) {
      defer { returned.withLock { $0 = .now } }
      return try Helper.run(
        URL(filePath: "/bin/sh"),
        ["-c", #"printf '%s\n' "$$" > "$1"; exec /bin/sleep 12"#, "fixture", marker.path],
        limit: 256, timeout: 6, cancellable: true)
    }
  }
  defer { request.cancel() }
  var pid: pid_t?
  for _ in 0..<180 {
    if let content = try? String(contentsOf: marker, encoding: .utf8),
      let value = pid_t(content.trimmingCharacters(in: .whitespacesAndNewlines)), value > 1
    {
      pid = value
      break
    }
    try await Task.sleep(for: .milliseconds(10))
  }
  let child = try #require(pid)
  let before = ContinuousClock.now
  request.cancel()
  do {
    _ = try await request.value
    Issue.record("The helper ignored cancellation")
  } catch is CancellationError {}
  // Take both measurements before issuing any assertions. The testing
  // framework can serialize reports from concurrent tests under load.
  let resumed = ContinuousClock.now
  let reaped = getpgid(child) == (-1) && errno == ESRCH
  let finished = try #require(returned.withLock { $0 })
  let worker = finished - before
  let total = resumed - before
  print("HELPER_CANCEL worker", worker, "caller", total)
  #expect(worker >= .zero && worker < .seconds(3))
  #expect(total < .seconds(3))
  #expect(reaped)
  let second = try await RecoveryIO.readCopy(on: queue) {
    try Helper.run(URL(filePath: "/bin/echo"), ["ready"], limit: 16, timeout: 3, cancellable: true)
  }
  #expect(second == Data("ready\n".utf8))
}

@Test func helperQueryCancellationBeforeStartDoesNotInvokeCommand() async throws {
  let cancelled = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try Helper.run(URL(filePath: "/bin/echo"), ["unused"], limit: 32, cancellable: true)
  }
  await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
}

@Test func helperQueryRejectsOversizeOutputEvenWithCancellation() throws {
  #expect(throws: Failure.self) {
    try Helper.run(URL(filePath: "/bin/echo"), ["longer"], limit: 6, cancellable: true)
  }
  #expect(
    try Helper.run(URL(filePath: "/bin/echo"), ["short"], limit: 6, cancellable: true)
      == Data("short\n".utf8))
}
