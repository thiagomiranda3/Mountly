import Foundation
import Synchronization
import Testing

@testable import MountCore

private actor Gate {
  private(set) var calls = 0
  private var open = false
  private var waiter: CheckedContinuation<Void, Never>?
  func arrive() async {
    calls += 1
    if !open { await withCheckedContinuation { waiter = $0 } }
  }
  func release() {
    open = true
    waiter?.resume()
    waiter = nil
  }
}

private func until(_ condition: () async -> Bool) async throws {
  for _ in 0..<500 {
    if await condition() { return }
    try await Task.sleep(for: .milliseconds(2))
  }
  throw Failure("Timed out waiting for reader")
}

func verifySharedRanges(_ source: Account? = nil) async throws {
  var profile = Profile()
  profile.kind = .demo
  profile.name = "Shared reads"
  let storage = try Storage(source ?? Account(profile, secret: ""), blockKiB: 64)
  let entry: Entry
  if source != nil {
    entry = try await storage.stat("stream.bin")
  } else {
    entry = Entry(name: "stream.bin", size: 4 << 20, etag: "\"v1\"")
  }
  try #require(entry.versioned)
  let gate = Gate()
  let reads = DiskReads { store, path, item, offset, count in
    await gate.arrive()
    if source != nil {
      return try await store.read(
        path, entry: item, at: Int64(offset), count: count, checkVersion: true)
    }
    return Data((offset..<(offset + count)).map { UInt8(truncatingIfNeeded: $0) })
  }
  defer { Task { await gate.release() } }
  let baseline = await storage.statistics()
  let count = 1 << 20
  func read(_ start: Int, _ n: Int) -> Task<Data, Error> {
    Task { try await reads.get(storage, path: entry.name, entry: entry, offset: start, count: n) }
  }
  let first = read(0, count)
  try await until { await gate.calls == 1 }
  let second = read(0, count)
  let third = read(511, 4096)
  let fourth = read(0, count)
  try await until { await reads.waiting == 4 }
  first.cancel()
  try await until { await reads.waiting == 3 }
  await #expect(throws: CancellationError.self) { try await first.value }
  await gate.release()
  let expected = Data((0..<count).map { UInt8(truncatingIfNeeded: $0) })
  #expect(try await second.value == expected)
  #expect(try await fourth.value == expected)
  #expect(try await third.value == expected.subdata(in: 511..<(511 + 4096)))
  #expect(await gate.calls == 1)
  #expect(await reads.waiting == 0)
  if source != nil {
    let after = await storage.statistics()
    #expect(after.requests - baseline.requests == 1)
    #expect(after.bytes - baseline.bytes == Int64(count))
    let sample = storage.transportHealth
    #expect(sample.operations == ["GET": 1, "LIST": 1])
    #expect(sample.lastSuccess != nil && sample.firstByteUS != nil)
    #expect(sample.downloaded >= count && sample.failures == 0)
    storage.setBillingStart(now: true)
    #expect(storage.usage.custom && storage.usage.counts[.received] == 0)
    var changed = entry
    changed.etag = "\"wrong-version\""
    await #expect(throws: Failure.self) {
      try await storage.read(entry.name, entry: changed, at: 1, count: 128)
    }
    let failed = storage.transportHealth
    #expect(storage.usage.counts[.reads] == 1)
    storage.setBillingStart(now: false)
    #expect(!storage.usage.custom && storage.usage.counts[.reads] == 2)
    #expect(storage.usage.counts[.lists] == 1)
    #expect(failed.failures == 1 && failed.lastFailure != nil)
    #expect(failed.lastSuccess == sample.lastSuccess)
    storage.resetSession()
    #expect(await storage.statistics().connected == false)
    let report = storage.transportHealth.report(.s3, reservations: 0, pending: 0, freeBytes: nil)
    #expect(
      !report.contains("stream.bin") && !report.contains("127.0.0.1") && !report.contains("fixture")
    )
    #expect(storage.transportHealth == failed)
    #expect(await storage.statistics().requests == 3)
    print("PASS shared cold reads, one GET, one cancelled reader, three completed")
  }
}

@Test func sharedRanges() async throws {
  try await verifySharedRanges()
}

@Test(arguments: [false, true])
func sessionChangeRetiresSharedAndWaitingRanges(image: Bool) async throws {
  let storage = try Storage(Account(imageProfile(), secret: "test"))
  let item = Entry(name: "ranges.bin", size: 8192, etag: "\"shared\"")
  let gate = Gate()
  defer { Task { await gate.release() } }
  let reads = DiskReads(forImage: image) { _, _, _, _, length in
    await gate.arrive()
    return Data(repeating: 7, count: length)
  }
  func request(_ position: Int) -> Task<Data, Error> {
    Task {
      try await reads.get(storage, path: item.name, entry: item, offset: position, count: 1024)
    }
  }
  var old = [request(0)]
  try await until { await gate.calls == 1 }
  for n in 1..<64 { old.append(request(n.isMultiple(of: 2) ? 0 : 4096)) }
  try await until { await reads.waiting == old.count }
  let originalSession = storage.sessionGeneration
  let start = ContinuousClock.now
  storage.resetSession()
  // Hold the first fetch until every previous reader has been released.
  // The time limit is only a guard against wedging the test on regression.
  for _ in 0..<500 {
    if await reads.waiting == 0 { break }
    try await Task.sleep(for: .milliseconds(2))
  }
  let left = await reads.waiting
  let elapsed = start.duration(to: .now)
  let next = request(0)
  try await until { await reads.waiting == left + 1 }
  // Delivery of a second delayed notification cannot retire the new read.
  await reads.sessionChanged(storage)
  #expect(await reads.waiting == 1)
  await gate.release()
  var refused = 0
  for task in old {
    do { _ = try await task.value } catch let failure as Failure where failure.status == 502 {
      refused += 1
    }
  }
  #expect(left == 0)
  #expect(refused == 64)
  #expect(try await next.value == Data(repeating: 7, count: 1024))
  // A request can first reach the actor after it has already changed
  // sessions. It cannot adopt the new generation or start a third fetch.
  do {
    _ = try await reads.get(
      storage, path: item.name, entry: item, offset: 0, count: 1024, session: originalSession)
    Issue.record("An old request started after the reset")
  } catch let issue as Failure { #expect(issue.status == 502) }
  #expect(await gate.calls == 2)
  #expect(await reads.waiting == 0)
  print(
    "SESSION_RANGES", image, elapsed, "waiting", left, "refused", refused, "calls", await gate.calls
  )
}

@Test func separateReadSessions() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Separate"
  let storage = try Storage(Account(p, secret: ""))
  let other = try Storage(Account(p, secret: ""))
  let gate = Gate()
  let reads = DiskReads { store, _, entry, _, count in
    await gate.arrive()
    if entry.etag == "\"v2\"" { throw Failure("Changed", 412) }
    return Data(repeating: store === storage ? 1 : 2, count: count)
  }
  defer { Task { await gate.release() } }
  func read(_ client: Storage, _ version: String) -> Task<Data, Error> {
    let entry = Entry(name: "same", size: 100, etag: version)
    return Task { try await reads.get(client, path: entry.name, entry: entry, offset: 0, count: 8) }
  }
  let first = read(storage, "\"v1\"")
  try await until { await gate.calls == 1 }
  let second = read(other, "\"v1\"")
  try await until { await reads.waiting == 2 }
  storage.resetSession()
  let third = read(storage, "\"v2\"")
  let fourth = read(storage, "\"v1\"")
  try await until { await reads.waiting == 3 }
  await gate.release()
  do {
    _ = try await first.value
    Issue.record("Returned the previous session")
  } catch let failure as Failure { #expect(failure.status == 502) }
  #expect(try await second.value == Data(repeating: 2, count: 8))
  do {
    _ = try await third.value
    Issue.record("Served a changed version")
  } catch let failure as Failure { #expect(failure.status == 412) }
  #expect(try await fourth.value == Data(repeating: 1, count: 8))
  #expect(await gate.calls == 4)
}

private func imageProfile() -> Profile {
  var p = Profile()
  p.name = "Image ranges"
  p.bucket = "image-reads"
  p.kind = .s3
  p.user = "fixture"
  p.host = "127.0.0.1"
  p.port = 12345
  p.allowPlain = true
  p.localDisk = true
  return p
}

private func localReadProfile(_ kind: Provider, in root: URL) throws -> Profile {
  var p = imageProfile()
  p.kind = kind
  if kind.cloud { p.host = "remote" }
  if kind == .sftp {
    let known = root.appendingPathComponent("known_hosts")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data().write(to: known)
    p.known = known.path
  }
  return p
}

@Test(arguments: [Provider.s3, .dav, .sftp])
func imageBurstBudgets(kind: Provider) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let ssd = BlockCache(root: root)
  let unit = 1 << 20
  let memory = ReadMemory(bytes: 8 * unit)
  func store(_ p: Profile, _ window: Int = 0) throws -> Storage {
    try Storage(Account(p, secret: "test"), blockKiB: window, cache: ssd, memory: memory)
  }
  let p = try localReadProfile(kind, in: root)
  let client = try store(p)
  #expect(client.readBatchLimit == 8 * unit)
  #expect(client.imageReadLimit == 2 * unit)
  #expect(client.batchLimit(power: true) == unit)
  for event: DispatchSource.MemoryPressureEvent in [.warning, .critical] {
    memory.adjust(event)
    #expect(client.imageReadLimit == unit)
    #expect(client.readBatchLimit == unit)
    memory.adjust(.normal)
    #expect(client.imageReadLimit == 2 * unit)
  }
  #expect(try store(p, 512).imageReadLimit == unit)
  var changed = p
  for other in [Provider.ftp, .ftps, .implicitFTPS] {
    changed.kind = other
    #expect(try store(changed).imageReadLimit == unit)
  }
  changed = p
  changed.localDisk = false
  #expect(try store(changed).imageReadLimit == unit)
  changed = p
  changed.bandwidth = 64
  #expect(try store(changed).imageReadLimit == unit)
  changed = p
  changed.readOnly = false
  changed.localEdits = true
  #expect(try store(changed).imageReadLimit == unit)
  for budget in VolumeMemory.allCases where budget != .automatic {
    changed = p
    changed.volumeMemory = budget
    let custom = try store(changed)
    #expect(custom.readBatchLimit <= budget.bytes)
    #expect(custom.imageReadLimit == (budget.bytes < 2 * unit ? unit : 2 * unit))
  }
  ssd.configure(bytes: 8 * unit)
  #expect(client.imageReadLimit == unit)
  ssd.configure(bytes: 0)
  #expect(client.imageReadLimit == 2 * unit)
}

@Test(arguments: [Provider.crypt, .drive, .onedrive, .dropbox])
func rcloneImageBudgets(kind: Provider) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let unit = 1 << 20
  let ssd = BlockCache(root: root)
  ssd.configure(bytes: 8 * unit)
  let memory = ReadMemory(bytes: 8 * unit)
  func store(_ p: Profile, _ window: Int = 0) throws -> Storage {
    try Storage(Account(p), blockKiB: window, cache: ssd, memory: memory)
  }
  var p = try localReadProfile(kind, in: root)
  let client = try store(p)
  #expect(client.imageReadLimit == 2 * unit)
  #expect(try store(p, 512).imageReadLimit == unit)
  for level: DispatchSource.MemoryPressureEvent in [.warning, .critical] {
    memory.adjust(level)
    #expect(client.imageReadLimit == unit)
    memory.adjust(.normal)
    #expect(client.imageReadLimit == 2 * unit)
  }
  for budget in VolumeMemory.allCases where budget != .automatic {
    var other = p
    other.volumeMemory = budget
    #expect(try store(other).imageReadLimit == (budget.bytes < 2 * unit ? unit : 2 * unit))
  }
  if kind == .dropbox {
    var native = p
    native.browserLogin = true
    native.host = native.loginRemote
    #expect(try store(native).imageReadLimit == unit)
  }
  p.bandwidth = 64
  #expect(try store(p).imageReadLimit == unit)
}

@Test(arguments: [Provider.sftp, .crypt, .drive, .onedrive, .dropbox])
func imageDoesNotShareAnUnversionedReadInProgress(kind: Provider) async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let client = try Storage(
    Account(localReadProfile(kind, in: root), secret: "fixture"), blockKiB: 0,
    cache: BlockCache(root: root), memory: ReadMemory(bytes: 8 << 20))
  let length = 2 << 20
  let file = Entry(name: "x", size: Int64(4 * length))
  try #require(!file.versioned)
  let gate = Gate()
  let reads = DiskReads(forImage: true) { _, _, _, start, count in
    #expect(start == length && count == length)
    await gate.arrive()
    return Data(repeating: UInt8(await gate.calls), count: count)
  }
  defer { Task { await gate.release() } }
  func read() -> Task<Data, Error> {
    Task {
      try await reads.get(client, path: "x", entry: file, offset: length, count: length)
    }
  }
  let first = read()
  try await until { await gate.calls == 1 }
  let next = read()
  try await until { await reads.waiting == 2 }
  await gate.release()
  #expect(try await first.value == Data(repeating: 1, count: length))
  #expect(try await next.value == Data(repeating: 2, count: length))
  #expect(await gate.calls == 2)
}

@Test func pinnedMemoryAgeIsIndependentOfAccess() throws {
  let memory = ReadMemory(bytes: 65536)
  let owner = UUID()
  let entry = Entry(name: "x", size: 16, etag: "\"abc\"")
  let bytes = Data(repeating: 3, count: 16)
  let before = ContinuousClock.now
  memory.put(owner, path: "x", entry: entry, at: 0, bytes: bytes)
  let since = ContinuousClock.now + .milliseconds(1)
  #expect(memory.get(owner, path: "x", entry: entry, at: 0, count: 16, since: before) == bytes)
  #expect(memory.get(owner, path: "x", entry: entry, at: 0, count: 16, since: since) == nil)
  #expect(
    memory.get(
      owner, path: "x", entry: entry, at: 8, count: 16, allowPrefix: true, since: since) == nil)
}

@Test(arguments: [Provider.s3, .sftp])
func imageReadsNeverCrossHoles(kind: Provider) async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let unit = 1 << 20
  let client = try Storage(
    Account(localReadProfile(kind, in: root), secret: "fixture"), blockKiB: 0,
    cache: BlockCache(root: root), memory: ReadMemory(bytes: 8 * unit))
  let file = Entry(name: "x", size: Int64(24 * unit), etag: kind == .s3 ? "\"v\"" : "")
  #expect(file.versioned == (kind == .s3))
  let stored = Mutex([Range<Int>]())
  let gate = Gate()
  let reads = DiskReads(forImage: true) { _, _, _, start, length in
    stored.withLock { $0.append(start..<(start + length)) }
    await gate.arrive()
    var data = Data()
    for i in stride(from: start, to: start + length, by: unit) {
      data.append(Data(repeating: UInt8(i / unit), count: unit))
    }
    return data
  }
  defer { Task { await gate.release() } }
  func read(_ start: Int) -> Task<Data, Error> {
    Task {
      try await reads.get(client, path: "x", entry: file, offset: start * unit, count: 2 * unit)
    }
  }
  let first = read(22)
  try await until { await gate.calls == 1 }
  let starts = [6, 0, 4, 2, 10, 12, 18]
  var active = [Task<Data, Error>]()
  for offset in starts {
    active.append(read(offset))
    let expected = active.count + 1
    try await until { await reads.waiting == expected }
  }
  let cancelled = read(8)
  try await until { await reads.waiting == 9 }
  cancelled.cancel()
  await #expect(throws: CancellationError.self) { try await cancelled.value }
  await gate.release()
  let head = try await first.value
  #expect(head.first == 22 && head.last == 23)
  for (task, offset) in zip(active, starts) {
    let bytes = try await task.value
    #expect(bytes.count == 2 * unit)
    #expect(bytes.first == UInt8(offset) && bytes.last == UInt8(offset + 1))
    #expect(bytes[bytes.startIndex + unit] == UInt8(offset + 1))
  }
  let ranges = stored.withLock { $0 }
  let expected = [22..<24, 0..<8, 10..<14, 18..<20].map {
    ($0.lowerBound * unit)..<($0.upperBound * unit)
  }
  #expect(ranges == expected)
  for (start, length) in [(-1, 1), (Int.max, 1), (0, -1), (0, Int.max), (24 * unit - 1, 2)] {
    await #expect(throws: Failure.self) {
      try await reads.get(client, path: "x", entry: file, offset: start, count: length)
    }
  }
  #expect(await reads.waiting == 0)
  #expect(await gate.calls == 4)
}

@Test func imageTransferBackpressureAndCancellation() async throws {
  let unit = 1 << 20
  let memory = ReadMemory(bytes: 24 * unit)
  let pool = memory.transfers
  var holding: ImageTransfers.Reservation? = try await pool.reserve(8 * unit)
  memory.adjust(.critical)
  let oversized = Task { try await pool.reserve(8 * unit) }
  try await until { pool.usage.waiting == 1 }
  let cancelled = Task { try await pool.reserve(unit) }
  try await until { pool.usage.waiting == 2 }
  cancelled.cancel()
  await #expect(throws: CancellationError.self) { try await cancelled.value }
  #expect(pool.usage.waiting == 1 && pool.usage.active == 8 * unit)
  let next = Task { try await pool.reserve(unit) }
  try await until { pool.usage.waiting == 2 }
  try #require(holding != nil)
  holding = nil
  // A queued request larger than the new limit may only run alone.
  try await until { pool.usage.waiting == 1 && pool.usage.active == 8 * unit }
  memory.adjust(.normal)
  try await until { pool.usage.waiting == 0 && pool.usage.active == 9 * unit }
  withExtendedLifetime(try await (oversized.value, next.value)) {
    #expect(pool.usage.peak == 9 * unit)
  }
}

@Test(arguments: [false, true])
func queuedImageReadRespectsConnectionReset(cancel: Bool) async throws {
  let unit = 1 << 20
  let memory = ReadMemory(bytes: 8 * unit)
  let client = try Storage(
    Account(imageProfile(), secret: "fixture"), blockKiB: 0, memory: memory)
  let pool = memory.transfers
  let file = Entry(name: "x", size: Int64(8 * unit), etag: "\"v1\"")
  let fetched = Mutex(0)
  let reads = DiskReads(forImage: true) { _, _, _, _, count in
    fetched.withLock { $0 += 1 }
    return Data(repeating: 5, count: count)
  }
  var holding: ImageTransfers.Reservation? = try await pool.reserve(8 * unit)
  let job = Task { try await reads.get(client, path: "x", entry: file, offset: 0, count: unit) }
  try await until { pool.usage.waiting == 1 }
  if cancel { job.cancel() } else { client.resetSession() }
  // The unrelated volume still owns all available memory. Abandon
  // this reservation and let small reads make progress independently.
  for _ in 0..<500 {
    if pool.usage.waiting == 0 { break }
    try await Task.sleep(for: .milliseconds(2))
  }
  let retired = pool.usage.waiting == 0
  #expect(retired)
  if retired {
    let small = try await reads.get(client, path: "x", entry: file, offset: 0, count: 1024)
    #expect(small.count == 1024 && small.first == 5)
    #expect(pool.usage.active == 8 * unit)
  }
  try #require(holding != nil)
  holding = nil
  do {
    _ = try await job.value
    Issue.record("Read past cancellation")
  } catch is CancellationError { #expect(cancel) } catch let failure as Failure {
    #expect(!cancel && failure.status == 502)
  }
  try await until { pool.usage.active == 0 && pool.usage.waiting == 0 }
  #expect(fetched.withLock { $0 } == (retired ? 1 : 0))
  do {
    let response = try await reads.fragment(client, path: "x", entry: file, offset: 0, count: unit)
    withExtendedLifetime(response.reservation) {
      #expect(pool.usage.active == unit)
      #expect(response.data.first == 5)
    }
  }
  try await until { pool.usage.active == 0 && pool.usage.waiting == 0 }
  #expect(fetched.withLock { $0 } == (retired ? 2 : 1))
}

@Test func imageReservationStress() async throws {
  let pool = ImageTransfers(bytes: 16 << 20)
  let unit = 1 << 20
  for round in 0..<12 {
    let tasks = (0..<100).map { i in
      Task {
        let n = ((i + round) % 8 + 1) * unit
        let permit = try await pool.reserve(n)
        await Task.yield()
        withExtendedLifetime(permit) {
          #expect(pool.usage.active >= n)
        }
      }
    }
    for (i, job) in tasks.enumerated() where i % 3 == 0 { job.cancel() }
    for job in tasks {
      do { try await job.value } catch is CancellationError {}
    }
    #expect(pool.usage.active == 0 && pool.usage.waiting == 0)
    #expect(pool.usage.peak <= pool.usage.limit)
  }
}

/// DiskImages can queue both sides of the oldest range while another file is open.
@Test(arguments: [Provider.s3, .sftp])
func queuedImageBurstsStayContiguous(kind: Provider) async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let size = 2 << 20
  let memory = ReadMemory(bytes: 8 << 20)
  let client = try Storage(
    Account(localReadProfile(kind, in: root), secret: "fixture"), blockKiB: 0,
    cache: BlockCache(root: root), memory: memory)
  let file = Entry(name: "x", size: Int64(12 * size), etag: kind == .s3 ? "\"v\"" : "")
  try #require(client.imageReadLimit == size && client.readBatchLimit == 4 * size)
  for (bias, order) in [
    (0, [3, 4, 5, 2, 0, 1, 6, 7]),
    (16 << 10, [4, 3, 2, 5, 7, 6, 0, 1, 5]),
    (123, [4, 3, 5, 2, 1, 0]),
  ] {
    let gate = Gate()
    defer { Task { await gate.release() } }
    let history = Mutex([Range<Int>]())
    let reads = DiskReads(forImage: true) { _, path, _, start, count in
      if path == "hold" {
        await gate.arrive()
        return Data([42])
      }
      history.withLock { $0.append(start..<(start + count)) }
      var data = Data(capacity: count)
      for offset in stride(from: start, to: start + count, by: size) {
        data.append(Data(repeating: UInt8((offset - bias) / size), count: size))
      }
      return data
    }
    let hold = Task {
      try await reads.get(client, path: "hold", entry: file, offset: 0, count: 1)
    }
    try await until { await gate.calls == 1 }
    var tasks = [Task<Data, Error>]()
    for index in order {
      tasks.append(
        Task {
          try await reads.get(
            client, path: "x", entry: file, offset: bias + index * size, count: size)
        })
      let expected = tasks.count + 1
      try await until { await reads.waiting == expected }
    }
    await gate.release()
    try #require(try await hold.value == Data([42]))
    for (task, index) in zip(tasks, order) {
      let bytes = try await task.value
      #expect(bytes == Data(repeating: UInt8(index), count: size))
    }
    let ranges = history.withLock { $0 }
    try #require(ranges.count == 2)
    #expect(ranges[0].contains(bias + order[0] * size))
    let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
    #expect(sorted[0].lowerBound == bias)
    #expect(sorted[0].upperBound == sorted[1].lowerBound)
    #expect(sorted[1].upperBound == bias + Set(order).count * size)
    #expect(ranges.allSatisfy { $0.count <= 4 * size })
    #expect(await reads.waiting == 0)
  }
}
