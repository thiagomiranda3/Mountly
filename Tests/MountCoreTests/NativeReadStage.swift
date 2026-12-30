import Foundation
import Testing

@testable import MountCore

private func demoReadStorage() throws -> Storage {
  var profile = Profile()
  profile.name = "Native read stage"
  profile.kind = .demo
  return try Storage(Account(profile))
}

@Test func nativeReadStageChecksRangePathVersionAndSession() async throws {
  let storage = try demoReadStorage()
  let path = "Leia-me.txt"
  let entry = try await storage.stat(path)
  let token = storage.sessionGeneration
  let range = 2..<(entry.size - 1)
  let stage = try await NativeReadStage(
    storage, path: path, entry: entry, range: range, session: token)
  #expect(storage.readActivity.snapshot()?.total.bytes == nil, "No successful response yet")
  #expect(stage.covers(path, entry: entry, range: range, session: token))
  #expect(stage.covers(path, entry: entry, range: 3..<8, session: token))
  #expect(!stage.covers(path, entry: entry, range: 1..<8, session: token))
  #expect(!stage.covers(path, entry: entry, range: 2..<entry.size, session: token))
  #expect(!stage.covers("other/" + path, entry: entry, range: range, session: token))
  var changed = entry
  changed.etag = "\"different\""
  #expect(!stage.covers(path, entry: changed, range: range, session: token))
  #expect(try stage.read(at: 5, through: 11) == Demo.hello[5..<11])
  #expect(throws: Failure.self) { try stage.read(at: 1, through: 4) }
  #expect(throws: Failure.self) { try stage.read(at: 2, through: entry.size) }
  storage.resetSession()
  #expect(!stage.covers(path, entry: entry, range: range, session: storage.sessionGeneration))
  await #expect(throws: Failure.self) {
    try await NativeReadStage(storage, path: path, entry: entry, range: range, session: token)
  }
}

@Test func nativeReadStageSupportsOverlappingReadsOfTheLastShortBlock() async throws {
  let storage = try demoReadStorage()
  let path = "Exemplos/100 GiB.bin"
  let entry = try await storage.stat(path)
  let range = (entry.size - (3 << 20) - 113)..<entry.size
  let stage = try await NativeReadStage(
    storage, path: path, entry: entry, range: range, session: storage.sessionGeneration)
  try await withThrowingTaskGroup(of: Data.self) { group in
    for length in [1, 113, 114, 65536, 2 << 20, 113] {
      group.addTask {
        let data = try stage.read(at: entry.size - Int64(length), through: entry.size)
        guard data.count == min(length, NativeReadStage.block) else { throw Failure("wrong size") }
        return data
      }
    }
    for try await data in group {
      #expect(data == Data(count: data.count))
    }
  }
}

#if DEBUG
  @Test func nativeReadStageChecksAnonymousFileBeforeAcceptingIt() async throws {
    let storage = try demoReadStorage()
    let path = "Exemplos/100 GiB.bin"
    let entry = try await storage.stat(path)
    let range: Range<Int64> = 71..<600073
    let token = storage.sessionGeneration
    let change: @Sendable (Int32) throws -> Void = { fd in
      let stage = try #require(storage.readActivity.preparations.first)
      #expect(stage.path == path && stage.length == Int64(range.count))
      #expect(stage.phase == .verifying(0))
      #expect(storage.readActivity.snapshot() == nil)
      var info = stat()
      try #require(fstat(fd, &info) == 0)
      #expect(info.st_nlink == 0 && info.st_size == range.count)
      #expect((info.st_mode & 0o077) == 0)
      #expect((fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0)
      var byte: UInt8 = 42
      try #require(pwrite(fd, &byte, 1, info.st_size - 1) == 1)
    }
    try await NativeReadStage.$beforeVerification.withValue(change) {
      do {
        _ = try await NativeReadStage(
          storage, path: path, entry: entry, range: range, session: token)
        Issue.record("Accepted changed bytes from disk")
      } catch let failure as Failure { #expect(failure.status == 502) }
      #expect(storage.readActivity.snapshot()?.total.bytes == nil, "No response on digest failure")
    }
    #expect(storage.readActivity.preparations.isEmpty)
    let reset: @Sendable (Int32) throws -> Void = { _ in storage.resetSession() }
    await NativeReadStage.$beforeVerification.withValue(reset) {
      await #expect(throws: Failure.self) {
        try await NativeReadStage(storage, path: path, entry: entry, range: range, session: token)
      }
    }
    #expect(storage.readActivity.preparations.isEmpty)
    #expect(storage.readActivity.snapshot() == nil)
  }
#endif

@Test func nativeReadDAVReplayDoesNotDuplicateOrMixPrefixes() async throws {
  let data = Data((0..<129).map { UInt8($0) })
  for change in [false, true] {
    let pipe = ReadPipe(expected: data.count, version: "\"same\"", verifyDAVPrefix: true)
    let ticket = try #require(pipe.subscribe())
    defer { ticket.cancel() }
    func feed(_ bytes: Data) -> Bool {
      bytes.withUnsafeBytes {
        pipe.receive($0.bindMemory(to: UInt8.self).baseAddress, count: $0.count)
      }
    }
    try #require(feed(data.prefix(73)))
    #expect(pipe.received == 73 && pipe.retryOffset() == 0)
    var second = data
    if change { second[69] ^= 1 }
    try #require(feed(second.prefix(55)))
    #expect(pipe.received == 73)
    #expect(feed(second.dropFirst(55)) != change)
    pipe.finish()
    var whole = Data()
    do {
      for try await part in ticket.stream { whole.append(part) }
      #expect(!change && whole == data)
    } catch let error as Failure {
      #expect(change && error.status == 412 && whole.isEmpty)
    }
    #expect(pipe.replayed == 73)
  }
  let object = ReadPipe(expected: data.count, version: "\"s3\"")
  let ticket = try #require(object.subscribe())
  defer { ticket.cancel() }
  try #require(
    data.withUnsafeBytes { object.receive($0.bindMemory(to: UInt8.self).baseAddress, count: 73) })
  #expect(object.retryOffset() == 73)
}

@Test func nativeReadStageHandsOneLateBlockToTheSameRead() async throws {
  let storage = try demoReadStorage()
  let path = "Exemplos/100 GiB.bin"
  let width: Int64 = 1 << 20
  let entry = Entry(name: "100 GiB.bin", size: width * 5 + 113, etag: "\"v1\"")
  let session = storage.sessionGeneration
  let stage = try await NativeReadStage(
    storage, path: path, entry: entry, range: 0..<entry.size, session: session)
  let now = ContinuousClock.now
  let first = width..<(2 * width)
  let next = (4 * width)..<(5 * width)
  var flights = NativeReadFlights()
  var active = flights.begin(path)
  func begin() {
    active = flights.begin(path)
    flights.attach(stage, to: active)
  }
  func offer() throws -> UInt64 {
    begin()
    let overlap = flights.share(active, entry: entry, range: first, session: session, now: now)
    try #require(overlap === stage)
    let ticket = flights.finish(active, success: true, now: now)
    return try #require(ticket)
  }
  func request(
    name: String? = nil, version: Entry? = nil, bytes: Range<Int64>? = nil,
    generation: UInt64? = nil, delay: Duration = .milliseconds(1)
  ) -> NativeReadStage? {
    guard let token = flights.current(name ?? path) else { return nil }
    return flights.share(
      token, entry: version ?? entry, range: bytes ?? next,
      session: generation ?? session, now: now + delay)
  }
  // The request belongs to the earlier full GET, never to another version
  // with the same length or to a new task after a pause in connectivity.
  let late = flights.begin(path)
  let fresh = flights.begin(path)
  flights.attach(stage, to: late)
  #expect(request(bytes: first) == nil)
  flights.attach(stage, to: fresh)
  #expect(flights.share(late, entry: entry, range: first, session: session) == nil)
  #expect(flights.finish(late, success: true) == nil)
  #expect(request(bytes: first) === stage)
  flights.invalidate()
  flights.attach(stage, to: fresh)
  #expect(request(bytes: first) == nil)
  let old = try offer()
  _ = try offer()
  flights.expire(old)
  #expect(request() === stage)
  #expect(request() == nil)
  _ = try offer()
  #expect(request(delay: NativeReadFlights.lifetime) == nil)
  _ = try offer()
  #expect(request(generation: session &+ 1) == nil)
  #expect(request() == nil)
  var other = entry
  other.etag = "\"v2\""
  _ = try offer()
  #expect(request(version: other) == nil)
  _ = try offer()
  #expect(request(name: "other/" + path) == nil)
  _ = try offer()
  #expect(request(bytes: first) == nil)
  _ = try offer()
  #expect(request(bytes: (3 * width + 1)..<(4 * width + 1)) == nil)
  _ = try offer()
  #expect(request(bytes: (4 * width)..<entry.size) == nil)
  let ticket = try offer()
  flights.expire(ticket)
  #expect(request() == nil)
  _ = try offer()
  flights.invalidate(path)
  #expect(request() == nil)
  begin()
  #expect(request(bytes: first) === stage)
  flights.invalidate()
  #expect(flights.finish(active, success: true) == nil)
  #expect(request() == nil)
  begin()
  #expect(flights.finish(active, success: true) == nil)
  begin()
  #expect(request(bytes: first) === stage)
  #expect(flights.finish(active, success: false) == nil)
  #expect(request() == nil)
}

@Test func nativeReadStageCannotExtendUnversionedReads() async throws {
  let storage = try demoReadStorage()
  let path = "Exemplos/100 GiB.bin"
  let entry = Entry(name: "100 GiB.bin", size: 3 << 20)
  let session = storage.sessionGeneration
  let stage = try await NativeReadStage(
    storage, path: path, entry: entry, range: 0..<entry.size, session: session)
  var flights = NativeReadFlights()
  let active = flights.begin(path)
  flights.attach(stage, to: active)
  let initial = flights.share(active, entry: entry, range: 0..<(1 << 20), session: session)
  #expect(initial === stage)
  #expect(flights.finish(active, success: true) == nil)
  #expect(
    flights.share(active, entry: entry, range: (1 << 20)..<(2 << 20), session: session) == nil)
}

@Test func nativeReadDeliveryReleasesTheTemporaryFileWithoutFurtherTraffic() async throws {
  let storage = try demoReadStorage()
  let path = "Exemplos/100 GiB.bin"
  let entry = Entry(name: "100 GiB.bin", size: 3 << 20, etag: "\"hold\"")
  let session = storage.sessionGeneration
  for stop in [false, true] {
    let delivery = NativeReadDelivery()
    weak var observed: NativeReadStage?
    do {
      let ticket = try #require(delivery.ticket(path, full: true))
      let stage = try await NativeReadStage(
        storage, path: path, entry: entry, range: 0..<entry.size, session: session)
      observed = stage
      try delivery.attach(stage, to: ticket)
      let overlap = try #require(delivery.ticket(path, full: false))
      let extra = delivery.share(overlap, entry: entry, range: 0..<(1 << 20), session: session)
      try #require(extra === stage)
      delivery.finish(ticket, success: true)
      if stop {
        delivery.stop()
        #expect(delivery.ticket(path, full: true) == nil)
        #expect(throws: CancellationError.self) { try delivery.attach(stage, to: ticket) }
      }
    }
    let deadline = ContinuousClock.now + .seconds(3)
    while observed != nil && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(observed == nil)
    #expect(delivery.ticket(path, full: false) == nil)
  }
}
