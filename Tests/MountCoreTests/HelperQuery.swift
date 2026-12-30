import Foundation
import Testing

@testable import MountCore

@Test func helperQueryCancellationReapsAnUnresponsiveReadAndAllowsRetry() async throws {
  let marker = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: marker) }
  let queue = DispatchQueue(label: "Mountly.test.local-helper")
  let request = Task {
    try await RecoveryIO.readCopy(on: queue) {
      try Helper.run(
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
  await #expect(throws: CancellationError.self) { _ = try await request.value }
  #expect(ContinuousClock.now - before < .seconds(3))
  let reaped = getpgid(child) == (-1) && errno == ESRCH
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
