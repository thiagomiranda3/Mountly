import Foundation
import Testing

@testable import MountCore

func verifyStream(_ storage: Storage) async throws {
  let entry = try await storage.stat("stream.bin")
  let range: Int64 = 3 << 20
  let before = await storage.statistics()
  var total = 0
  var blocks = 0
  try await storage.consume(entry.name, entry: entry, range: 17..<(17 + range)) { block in
    if blocks == 0 {
      // The listing queue must stay responsive while the consumer is busy.
      let active = await storage.statistics()
      #expect(active.bytes >= before.bytes + Int64(block.count))
      let same = try await storage.stat(entry.name)
      #expect(same == entry)
      try await Task.sleep(for: .milliseconds(40))
    }
    guard block.first == UInt8(truncatingIfNeeded: total + 17),
      block.last == UInt8(truncatingIfNeeded: total + 16 + block.count),
      block.count <= 256 << 10
    else { throw Failure("Invalid stream boundary") }
    total += block.count
    blocks += 1
  }
  #expect(total == Int(range) && blocks > 4)
  let after = await storage.statistics()
  #expect(after.requests == before.requests + 1)
  #expect(after.bytes == before.bytes + range)
  if storage.profile.kind == .sftp {
    await #expect(throws: CancellationError.self) {
      try await storage.consume(entry.name, entry: entry, range: 0..<entry.size) { _ in
        throw CancellationError()
      }
    }
    #expect(try await storage.stat(entry.name) == entry)
  }
}

// A real curl callback runs on a blocking-capable queue. A producer on
// Swift's cooperative pool can occupy the last worker while it waits for
// the async consumer on that same pool to acknowledge a block.
func testStreamProducer(_ produce: @escaping @Sendable () -> Bool) -> Task<Bool, Never> {
  Task {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: produce())
      }
    }
  }
}

@Test func abortWhenBackpressured() async throws {
  let pipe = ReadPipe(expected: 10 << 20)
  let reader = try #require(pipe.subscribe())
  defer { pipe.cancel() }
  let feeder = testStreamProducer {
    let bytes = Data(repeating: 87, count: 128 << 10)
    for _ in 0..<80 {
      if !bytes.withUnsafeBytes({
        pipe.receive($0.bindMemory(to: UInt8.self).baseAddress, count: $0.count)
      }) {
        return false
      }
    }
    return true
  }
  var iterator = reader.stream.makeAsyncIterator()
  let first = try await iterator.next()
  #expect(first?.count == 128 << 10)
  pipe.cancel()
  #expect(await feeder.value == false)
  #expect(pipe.received <= 3 * 128 << 10)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func resumeConditionally() async throws {
  var profile = Profile()
  profile.kind = .dav
  profile.name = "Interrupted"
  profile.host = "127.0.0.1"
  profile.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  profile.allowPlain = true
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let client = try Storage(Account(profile))
  for name in ["bad-first-range", "bad-first-tag"] {
    let entry = try await client.stat(name)
    await #expect(throws: Failure.self) {
      try await client.read(name, entry: entry, at: 0, count: 4096)
    }
  }
  for path in [
    "resume", "bad-first-tag", "bad-first-range", "changed", "wrong-range", "missing-tag", "weak",
    "drop-twice",
  ] {
    let file = root.appendingPathComponent(path)
    let before = await client.statistics().requests
    if path == "resume" {
      try await client.download(path, to: file, control: DownloadControl()) { _, _ in }
      let matches = try checkPayload(file)
      #expect(matches)
      #expect(await client.statistics().requests == before + 4)
    } else {
      await #expect(throws: Failure.self) {
        try await client.download(path, to: file, control: DownloadControl()) { _, _ in }
      }
      #expect(!FileManager.default.fileExists(atPath: file.path))
      let calls = await client.statistics().requests - before
      #expect(calls == (path == "weak" || path.hasPrefix("bad-first") ? 2 : 3))
    }
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["resume"])
  let control = DownloadControl()
  let destination = root.appendingPathComponent("paused")
  let paused = AsyncStream<Void>.makeStream()
  let state = PauseOnce()
  let job = Task {
    defer { paused.continuation.finish() }
    try await client.download("pause", to: destination, control: control) { done, total in
      if done > 0 && done < total, await state.once() {
        control.pause()
        paused.continuation.yield(())
      }
    }
  }
  defer {
    control.cancel()
    job.cancel()
  }
  for await _ in paused.stream { break }
  for _ in 0..<60 {
    if !(await client.statistics().streaming) { break }
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(await client.statistics().streaming == false)
  #expect(!FileManager.default.fileExists(atPath: destination.path))
  #expect(try await client.stat("resume").size == 4 << 20)
  control.resume()
  try await job.value
  #expect(try checkPayload(destination))
}

private actor PauseOnce {
  private var used = false
  func once() -> Bool {
    defer { used = true }
    return !used
  }
}

private func checkPayload(_ file: URL) throws -> Bool {
  let data = try Data(contentsOf: file)
  return data.count == 4 << 20
    && data.withUnsafeBytes { bytes in
      let buffer = bytes.bindMemory(to: UInt8.self)
      return !buffer.indices.contains { buffer[$0] != UInt8(truncatingIfNeeded: $0) }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func persistentVerifiedCopy() async throws {
  var p = Profile()
  p.kind = .dav
  p.name = "PersistentCopy"
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let dest = root.appendingPathComponent("verified")
  let before = try Storage(Account(p))
  let control = DownloadControl()
  await #expect(throws: CancellationError.self) {
    try await before.download("pause", to: dest, control: control, verifiedCopy: true) {
      done, total in
      if done > 0 && done < total { control.cancel() }
    }
  }
  #expect(!FileManager.default.fileExists(atPath: dest.path))
  let partial = CopyCheckpoint.folder(for: dest).appendingPathComponent("content")
  let offset = try Data(contentsOf: partial).count
  try #require(offset > 0 && offset < 4 << 20)
  let after = try Storage(Account(p))
  try await after.download("pause", to: dest, control: DownloadControl(), verifiedCopy: true) {
    _, _ in
  }
  #expect(try checkPayload(dest))
  // Recheck the prefix in the same DAV response as the new bytes.
  #expect(await after.statistics().bytes == Int64(4 << 20))
  #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["verified"])
}

@Test func invalidateDuringRead() async throws {
  var profile = Profile()
  profile.kind = .demo
  profile.name = "Session change"
  let storage = try Storage(Account(profile))
  let name = "Exemplos/100 GiB.bin"
  let file = try await storage.stat(name)
  var chunks = 0
  do {
    try await storage.consume(name, entry: file, range: 0..<(1 << 20)) { _ in
      chunks += 1
      if chunks == 1 { storage.resetSession() }
    }
    Issue.record("Read crossed a session reset")
  } catch let error as Failure {
    #expect(error.status == 502)
  }
  #expect(chunks == 1)
  #expect(try await storage.read(name, entry: file, at: 0, count: 1) == Data([0]))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func reconnectVerifiedCopy() async throws {
  var p = Profile()
  p.kind = .dav
  p.name = "Reconnect"
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let dest = root.appendingPathComponent("reconnected")
  let storage = try Storage(Account(p))
  do {
    try await storage.download(
      "reconnect", to: dest, control: DownloadControl(), verifiedCopy: true
    ) {
      done, total in
      if done > 0 && done < total { storage.resetSession() }
    }
    Issue.record("Published an interrupted read")
  } catch let failure as Failure {
    #expect(failure.status == 502)
  }
  #expect(!FileManager.default.fileExists(atPath: dest.path))
  let saved = CopyCheckpoint.folder(for: dest).appendingPathComponent("content")
  let prefix = try Data(contentsOf: saved)
  let offset = prefix.count
  try #require(offset > 0 && offset < 4 << 20)
  for _ in 0..<100 {
    if !(await storage.statistics().streaming) { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  let cold = await storage.statistics()
  #expect(!cold.streaming && !cold.connected && cold.entries == 0)
  for status in [502, 403] {
    do {
      try await storage.download(
        "reconnect", to: dest, control: DownloadControl(), verifiedCopy: true
      ) { _, _ in }
      Issue.record("Unexpected publication after disconnection or expired access")
    } catch let error as Failure {
      #expect(error.status == status)
    }
    #expect(!FileManager.default.fileExists(atPath: dest.path))
    #expect(try Data(contentsOf: saved) == prefix)
    storage.resetSession()
  }
  try await storage.download("reconnect", to: dest, control: DownloadControl(), verifiedCopy: true)
  {
    _, _ in
  }
  #expect(try checkPayload(dest))
  #expect(await storage.statistics().bytes - cold.bytes == Int64(4 << 20))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func concurrentNetworkReads() async throws {
  var p = Profile()
  p.kind = .dav
  p.name = "Shared"
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  let gates = URL(
    fileURLWithPath: try #require(
      ProcessInfo.processInfo.environment["MOUNTLY_READER_BARRIER"]), isDirectory: true)
  let storage = try Storage(Account(p), blockKiB: 64, memory: ReadMemory(bytes: 4 << 20))
  let small = try await storage.stat("group-small")
  let bulk = try await storage.stat("group-bulk")
  let lag = try await storage.stat("group-slow")
  let before = await storage.statistics()
  let initialOperations = storage.transportHealth.operations
  let contents = Data((0...255).map(UInt8.init))
  var expected = Data()
  for _ in 0..<(4 << 20) / 256 { expected.append(contents) }
  func release(_ entry: Entry) throws {
    try Data().write(to: gates.appendingPathComponent(entry.name))
  }
  func ticket(_ entry: Entry) async throws -> StreamTicket {
    try #require(
      try await storage.openStream(
        entry.name, entry: entry,
        range: 0..<entry.size, session: storage.sessionGeneration))
  }
  func read(
    _ entry: Entry, _ prepared: StreamTicket? = nil, waiting: AsyncStream<Void>? = nil,
    pause: Int = 0
  )
    -> Task<Data, Error>
  {
    Task {
      var result = Data()
      var delayed = false
      let count = prepared == nil ? Int64(256 << 10) : entry.size
      try await storage.consume(entry.name, entry: entry, range: 0..<count, prepared: prepared) {
        part in
        if result.isEmpty, let waiting { for await _ in waiting {} }
        if pause > 0 && !delayed && result.count >= 1 << 20 {
          delayed = true
          try await Task.sleep(for: .milliseconds(pause))
        }
        result.append(part)
      }
      if pause > 0 { #expect(delayed) }
      return result
    }
  }

  // The HTTP fixture waits until the selected task returns CancellationError.
  // Neither cancellation nor the number of coalesced GETs depends on CI speed.
  let ranges = (0..<3).map { _ in read(small) }
  let deadline = ContinuousClock.now.advanced(by: .seconds(8))
  while await storage.networkReads.waiting != 3 && ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(2))
  }
  try #require(await storage.networkReads.waiting == 3)
  ranges[0].cancel()
  await #expect(throws: CancellationError.self) { try await ranges[0].value }
  try release(small)
  for range in ranges.dropFirst() {
    #expect(try await range.value == expected.prefix(256 << 10))
  }
  // The first listing can expire on a busy Mac. Exercise the same
  // metadata revalidation deterministically in the dedicated fixture.
  let refresh = ProcessInfo.processInfo.environment["MOUNTLY_SHARED_READ_DELAY_MS"] != nil
  if refresh { storage.refresh() }
  let one = try await ticket(bulk)
  let two = try await ticket(bulk)
  let three = try await ticket(bulk)
  try #require(one.pipe === two.pipe && two.pipe === three.pipe)
  let first = read(bulk, one)
  let second = read(bulk, two)
  let pause = try #require(
    Int(ProcessInfo.processInfo.environment["MOUNTLY_SHARED_READ_DELAY_MS"] ?? "0"))
  try #require((0...1000).contains(pause))
  let third = read(bulk, three, pause: pause)
  first.cancel()
  await #expect(throws: CancellationError.self) { try await first.value }
  try release(bulk)
  let start = ContinuousClock.now
  #expect(try await second.value == expected)
  let fastTime = start.duration(to: .now)
  #expect(try await third.value == expected)
  let shared = await storage.statistics()
  func requestedRanges(_ file: Entry) throws -> [String] {
    let url = gates.appending(component: file.name + ".ranges")
    return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
  }
  let operations = storage.transportHealth.operations
  let gets = operations["GET", default: 0] - initialOperations["GET", default: 0]
  let listings = operations["LIST", default: 0] - initialOperations["LIST", default: 0]
  print(
    "SHARED delay_ms=\(pause) gets=\(gets) lists=\(listings)",
    "bytes=\(shared.bytes - before.bytes) first=\(fastTime)")
  #expect(try requestedRanges(small) == ["0-\((256 << 10) - 1)"])
  #expect(try requestedRanges(bulk) == ["0-\(bulk.size - 1)"])
  #expect(gets == 2)
  #expect(shared.requests == before.requests + gets + listings)
  if refresh { #expect(listings >= 1) }
  #expect(shared.bytes == before.bytes + (256 << 10) + bulk.size)

  let a = try await ticket(lag)
  let b = try await ticket(lag)
  try #require(a.pipe === b.pipe)
  let (wait, signal) = AsyncStream<Void>.makeStream()
  defer { signal.finish() }
  let slow = read(lag, a, waiting: wait)
  let fast = read(lag, b)
  try release(lag)
  let began = ContinuousClock.now
  #expect(try await fast.value == expected)
  let leader = began.duration(to: .now)
  signal.finish()
  #expect(try await slow.value == expected)
  let end = await storage.statistics()
  print(
    "SHARED_FALLBACK requests=\(end.requests - shared.requests)",
    "bytes=\(end.bytes - shared.bytes) first=\(leader)")
  // Reject a complete second download, gaps, overlaps and unaccounted
  // requests even if the assembled bytes happen to be correct.
  let reads = try requestedRanges(lag)
  let final = storage.transportHealth.operations
  let reloads = final["LIST", default: 0] - operations["LIST", default: 0]
  let repeated = end.bytes - shared.bytes - lag.size
  try #require(repeated > 0 && repeated < lag.size)
  try #require(reads.count > 1)
  #expect(reads.first == "0-\(lag.size - 1)")
  var next = lag.size - repeated
  for range in reads.dropFirst() {
    let parts = range.split(separator: "-", omittingEmptySubsequences: false)
    try #require(parts.count == 2)
    #expect(parts[0] == String(next))
    let last = try #require(Int64(parts[1]))
    try #require(last >= next && last < lag.size)
    next = last + 1
  }
  #expect(next == lag.size)
  #expect(final["GET", default: 0] == operations["GET", default: 0] + reads.count)
  #expect(end.requests == shared.requests + reads.count + reloads)

  // Cancellation can land between the final small block and the consumer’s
  // return. A checked copy must not treat that as successful completion.
  let last = Task {
    try await storage.consume(small.name, entry: small, range: 0..<(64 << 10)) { _ in
      withUnsafeCurrentTask { $0?.cancel() }
    }
  }
  await #expect(throws: CancellationError.self) { try await last.value }
}

#if DEBUG
  @Test(arguments: [false, true], [false, true])
  func sharedReaderSurvivesCancellationDuringBackpressure(
    _ paired: Bool, _ cancelLast: Bool
  ) async throws {
    let block = 128 << 10
    let count = 18
    let pipe = ReadPipe(expected: count * block, version: "\"pinned\"", paired: paired)
    defer { pipe.cancel() }
    let leader = try #require(pipe.subscribe())
    let remaining = try #require(pipe.subscribe())
    let (waiting, signal) = AsyncStream<Void>.makeStream()
    let producer = testStreamProducer {
      defer { signal.finish() }
      return ReadPipe.$beforeReaderWait.withValue({
        leader.cancel()
        signal.yield()
        signal.finish()
      }) {
        for index in 0..<count {
          let chunk = Data(repeating: UInt8(index), count: block)
          guard
            chunk.withUnsafeBytes({
              pipe.receive($0.bindMemory(to: UInt8.self).baseAddress, count: $0.count)
            })
          else { return false }
        }
        pipe.finish()
        return true
      }
    }
    do {
      for try await data in leader.stream { leader.acknowledge(data) }
      Issue.record("The leading reader was not cancelled")
    } catch is CancellationError {}
    var events = waiting.makeAsyncIterator()
    try #require(await events.next() != nil)
    // The remaining reader is now the only subscriber. Even if it takes
    // longer than both grace periods it must not need another GET.
    try await Task.sleep(for: .milliseconds(190))
    #expect(pipe.published == Int64(4 * block))
    if cancelLast {
      remaining.cancel()
      #expect(await !producer.value)
      #expect(!pipe.active)
      #expect(pipe.published == Int64(4 * block))
      return
    }
    var drained = 0
    for try await data in remaining.stream {
      #expect(data == Data(repeating: UInt8(drained), count: block))
      drained += 1
      remaining.acknowledge(data)
    }
    #expect(await producer.value)
    #expect(drained == count)
  }
#endif

@Test func sharedReadGraceNeverRenewsOnAnAcknowledgement() {
  let start = ContinuousClock.now
  var grace = SharedReadGrace()
  grace.delivered(at: start)
  #expect(grace.allowance(at: start + .microseconds(50)) == .milliseconds(12))
  #expect(grace.allowance(at: start + .milliseconds(20)) == .milliseconds(80))
  #expect(grace.allowance(at: start + .seconds(3)) == .milliseconds(100))
  grace.charge(.milliseconds(65))
  grace.delivered(at: start + .seconds(4))
  #expect(grace.allowance(at: start + .seconds(5)) == .milliseconds(35))
  grace.charge(.milliseconds(32))
  #expect(grace.allowance(at: start + .seconds(5)) == .milliseconds(3))
  grace.charge(.milliseconds(12))
  grace.delivered(at: start + .seconds(6))
  #expect(grace.allowance(at: start + .seconds(7)) == .zero)
}

@Test(arguments: [false, true])
func pairedTailUsesOnlyTheReservedAllowance(_ fits: Bool) async throws {
  let block = 128 << 10
  let count = fits ? 12 : 13
  let pipe = ReadPipe(expected: count * block, version: "\"pair\"", paired: true)
  let fast = try #require(pipe.subscribe())
  let slow = try #require(pipe.subscribe())
  defer { pipe.cancel() }
  let feeder = testStreamProducer {
    for index in 0..<count {
      let data = Data(repeating: UInt8(index), count: block)
      if !data.withUnsafeBytes({
        pipe.receive($0.bindMemory(to: UInt8.self).baseAddress, count: $0.count)
      }) {
        return false
      }
    }
    pipe.finish()
    return true
  }
  var drained = 0
  for try await data in fast.stream {
    #expect(data == Data(repeating: UInt8(drained), count: block))
    drained += 1
    fast.acknowledge(data)
  }
  #expect(await feeder.value)
  #expect(drained == count)
  // The second reader deliberately waits until the first is finished.
  var held = 0
  do {
    for try await data in slow.stream {
      #expect(data == Data(repeating: UInt8(held), count: block))
      held += 1
      slow.acknowledge(data)
    }
    #expect(fits)
  } catch { #expect(!fits) }
  #expect(held == (fits ? count : 4))
}

@Test(arguments: [true, false])
func cancellationBeforeStartReleasesPairedReader(_ paused: Bool) async throws {
  let pipe = ReadPipe(expected: 8 << 20, version: "\"pair\"", paired: true)
  let ticket = try #require(pipe.subscribe())
  let control = DownloadControl()
  var p = Profile()
  p.name = "Local"
  p.kind = .demo
  let store = try Storage(Account(p))
  let entry = Entry(name: "file", size: 8 << 20, etag: "\"pair\"")
  if paused { control.pause() } else { control.cancel() }
  do {
    try await store.consume(
      "file", entry: entry, range: 0..<entry.size, prepared: ticket, copyControl: control
    ) { _ in
      Issue.record("An inactive reader received bytes")
    }
    Issue.record("Inactive reader completed")
  } catch {
    if !paused { #expect(error is CancellationError) }
  }
  #expect(!pipe.active)
  control.cancel()
}
