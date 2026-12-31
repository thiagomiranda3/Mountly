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
  let fd = open(marker.path, O_EVTONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw POSIXError(.EIO) }
  let signal = DispatchSource.makeFileSystemObjectSource(
    fileDescriptor: fd, eventMask: .write, queue: observer)
  signal.setCancelHandler { close(fd) }
  let observed = Mutex<(pid_t, ContinuousClock.Instant)?>(nil)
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
  // The test harness can suspend a timer or an assertion while hundreds of
  // cases report together. Cancel directly on the child’s ready signal. Also
  // check on registration, in case the write beat the event subscription.
  let cancelWhenReady: @Sendable () -> Void = {
    guard let content = try? String(contentsOf: marker, encoding: .utf8),
      let pid = pid_t(content.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
    else { return }
    let first = observed.withLock { value in
      guard value == nil else { return false }
      value = (pid, .now)
      return true
    }
    if first { request.cancel() }
  }
  signal.setRegistrationHandler(handler: cancelWhenReady)
  signal.setEventHandler(handler: cancelWhenReady)
  signal.activate()
  defer { signal.cancel() }

  let result = await request.result
  let resumed = ContinuousClock.now
  let sample = observed.withLock { $0 }
  let reaped = sample.map { getpgid($0.0) == (-1) && errno == ESRCH } ?? false
  do {
    _ = try result.get()
    Issue.record("The helper ignored cancellation")
  } catch is CancellationError {}
  let (_, before) = try #require(sample)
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

@Test(arguments: [0, 1, 65535, 65536, 65537, 1 << 20, (2 << 20) + 1])
func helperQueryBoundsAndSliceLifetime(length: Int) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let path = dir.appendingPathComponent("payload")
  var contents = Data(repeating: 0x5a, count: length)
  if length > 0 { contents[length - 1] = 0x92 }
  try contents.write(to: path)
  let tool = URL(filePath: "/bin/cat")
  let limit = max(1, length)
  let start = length / 2
  let tail = try autoreleasepool {
    let bytes = try Helper.run(tool, [path.path], limit: limit, cancellable: true)
    try #require(bytes == contents)
    return bytes[start...]
  }
  if length > 1 {
    #expect(throws: Failure.self) {
      try Helper.run(tool, [path.path], limit: length - 1, cancellable: true)
    }
  }
  if length <= 65537 {
    let short = try Helper.run(tool, [path.path], limit: (1 << 20) + 17)
    #expect(short == contents)
  }
  let second = try Helper.run(tool, [path.path], limit: limit + 1)
  #expect(second == contents)
  #expect(tail == contents[start...])
  // A child can deliver every expected byte and then report an error.
  // The parent must not hand that allocation to the caller.
  if length == 1 << 20 {
    #expect(throws: Failure.self) {
      try Helper.run(tool, [path.path, dir.appendingPathComponent("missing").path], limit: limit)
    }
  }
}
