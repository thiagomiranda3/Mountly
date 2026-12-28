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

@Test func abortWhenBackpressured() async throws {
  let pipe = ReadPipe(expected: 10 << 20)
  let reader = try #require(pipe.subscribe())
  let feeder = Task.detached {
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
  #expect(await after.statistics().bytes == Int64((4 << 20) - offset))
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
  #expect(await storage.statistics().bytes - cold.bytes == Int64((4 << 20) - offset))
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
  let storage = try Storage(Account(p), blockKiB: 64)
  let entry = try await storage.stat("share")
  let before = await storage.statistics()
  let contents = Data((0...255).map(UInt8.init))
  var expected = Data()
  for _ in 0..<(4 << 20) / 256 { expected.append(contents) }
  func read(_ count: Int64, slow: Bool = false) -> Task<Data, Error> {
    Task {
      var result = Data()
      try await storage.consume(entry.name, entry: entry, range: 0..<count) { part in
        if result.isEmpty && slow { try await Task.sleep(for: .milliseconds(700)) }
        result.append(part)
      }
      return result
    }
  }
  for size in [Int64(256 << 10), entry.size] {
    let first = read(size)
    for _ in 0..<100 {
      if size == entry.size {
        if await storage.statistics().streaming { break }
      } else if await storage.networkReads.waiting == 1 {
        break
      }
      try await Task.sleep(for: .milliseconds(2))
    }
    let second = read(size)
    let third = read(size)
    try await Task.sleep(for: .milliseconds(60))
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(try await second.value == expected.prefix(Int(size)))
    #expect(try await third.value == expected.prefix(Int(size)))
  }
  let shared = await storage.statistics()
  #expect(shared.requests == before.requests + 2)
  #expect(shared.bytes == before.bytes + (256 << 10) + entry.size)

  let slow = read(entry.size, slow: true)
  let fast = read(entry.size)
  #expect(try await fast.value == expected)
  #expect(try await slow.value == expected)
  let end = await storage.statistics()
  #expect(end.requests > shared.requests + 1)
  #expect(end.bytes < shared.bytes + 2 * entry.size)
}
