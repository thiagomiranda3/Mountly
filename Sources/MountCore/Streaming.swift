import CMount
import CryptoKit
import Foundation
import Synchronization

/// Only a reader with a pinned version can fall behind and switch to
/// independent conditional ranges. Never silently drop a chunk.
private struct ReaderBehind: Error {}
struct DAVReaderBehind: Error {}

/// A scheduling pause can make a healthy subscriber fall four blocks
/// behind. Spend at most one more four-block interval waiting for it.
/// All ordinary subscribers share one budget for the entire response.
struct SharedReadGrace {
  private(set) var remaining = Duration.milliseconds(100)
  private var lastDelivery: ContinuousClock.Instant?

  func allowance(at now: ContinuousClock.Instant) -> Duration {
    let interval = lastDelivery?.duration(to: now) ?? .zero
    return min(remaining, max(.milliseconds(12), interval * 4))
  }

  mutating func charge(_ elapsed: Duration) {
    remaining = max(.zero, remaining - max(.zero, elapsed))
  }

  mutating func delivered(at now: ContinuousClock.Instant) { lastDelivery = now }
}

/// A second explicit copy subscribes before the producer can emit. The
/// primary and companion always have different consumers and cancellation.
final class CompanionStream: Sendable {
  private let slot = Mutex<StreamTicket?>(nil)
  func attach(to pipe: ReadPipe) { slot.withLock { $0 = pipe.subscribe() } }
  func take() -> StreamTicket? {
    slot.withLock { value in
      defer { value = nil }
      return value
    }
  }
  deinit { take()?.cancel() }
}

struct StreamTicket: Sendable {
  let stream: AsyncThrowingStream<Data, Error>
  let pipe: ReadPipe
  let id: Int
  func cancel() { pipe.detach(id) }
  func acknowledge(_ bytes: Data) { pipe.acknowledge(id, bytes: bytes.count) }
}

/// The GCD producer can queue two chunks ahead of the fastest reader.
/// A slow reader can lag by two more before it switches to checked ranges.
/// A bounded final tail may fit entirely in an explicit pair's reservation.
final class ReadPipe: @unchecked Sendable {
  #if DEBUG
    @TaskLocal static var beforeReaderWait: (@Sendable () -> Void)?
  #endif
  static let receiver: receive_fn = { context, ptr, len in
    guard let context else { return 0 }
    return Unmanaged<ReadPipe>.fromOpaque(context).takeUnretainedValue().receive(ptr, count: len)
      ? 1 : 0
  }
  private typealias Output = AsyncThrowingStream<Data, Error>.Continuation
  private struct Reader {
    let output: Output
    var queued = 0
    var acknowledged: Int64 = 0
  }
  private let condition = NSCondition()
  private var readers: [Int: Reader] = [:]
  private var nextID = 0
  // The transport is owned by the pipe. Individual copies may detach
  // independently and only the last one can wake the shared channel.
  let readWaiters = ReadWaiters()
  private var aborted = false, completed = false
  private var emitted: Int64 = 0
  var published: Int64 { condition.withLock { emitted } }
  // Producer only
  private var staging = Data()
  private let allowance: CopyAllowance?
  private var window = CopyWindow()
  private var grace = SharedReadGrace()
  private var lastBlock: ContinuousClock.Instant?
  #if MOUNTLY_BENCH
    private let fixedBlock: Int? = {
      guard let kib = ProcessInfo.processInfo.environment["MOUNTLY_COPY_KIB"].flatMap(Int.init),
        [64, 128, 256, 512].contains(kib)
      else { return nil }
      return kib << 10
    }()
  #endif
  private var blockSize: Int {
    #if MOUNTLY_BENCH
      if let fixedBlock { return fixedBlock }
    #endif
    return window.block
  }
  private let expected: Int
  private let paired: Bool
  private(set) var received = 0
  // Producer only. Some DAV servers derive their validator from inode,
  // size and modification time. If the connection breaks, one new response
  // must prove the entire already delivered prefix before adding any suffix.
  private var davHash: SHA256?
  private var replay: DAVPrefix?
  private(set) var replayed = 0
  private(set) var changed = false

  func retryOffset() -> Int {
    guard let hash = davHash else { return received }
    replay = DAVPrefix(size: Int64(received), digest: hash.finalize())
    davHash = nil
    return 0
  }

  let version: String
  init(
    expected: Int, version: String = "", paired: Bool = false, allowance: CopyAllowance? = nil,
    verifyDAVPrefix: Bool = false
  ) {
    if verifyDAVPrefix { davHash = SHA256() }
    self.allowance = allowance
    self.paired = paired
    self.version = version
    self.expected = expected
  }
  var active: Bool { condition.withLock { !aborted } }

  func subscribe() -> StreamTicket? {
    condition.withLock {
      guard !aborted, !completed, emitted == 0, readers.count < 16,
        nextID == 0 || !version.isEmpty
      else { return nil }
      let (stream, output) = AsyncThrowingStream.makeStream(of: Data.self, throwing: Error.self)
      nextID += 1
      readers[nextID] = Reader(output: output)
      return StreamTicket(stream: stream, pipe: self, id: nextID)
    }
  }
  func cancel() { close(CancellationError(), cancelled: true) }
  private func close(_ error: Error?, cancelled: Bool = false) {
    let pending = condition.withLock {
      completed = true
      aborted = aborted || cancelled
      defer {
        readers.removeAll()
        condition.broadcast()
      }
      return readers
    }
    if cancelled { readWaiters.wake() }
    for reader in pending.values { reader.output.finish(throwing: error) }
  }
  fileprivate func detach(_ id: Int) {
    let (reader, last) = condition.withLock {
      let removed = readers.removeValue(forKey: id)
      let last = removed != nil && readers.isEmpty && !completed
      if last { aborted = true }
      condition.signal()
      return (removed, last)
    }
    if last { readWaiters.wake() }
    reader?.output.finish(throwing: CancellationError())
  }
  fileprivate func acknowledge(_ id: Int, bytes: Int) {
    condition.withLock {
      readers[id]?.queued -= 1
      readers[id]?.acknowledged += Int64(bytes)
      condition.signal()
    }
  }
  private func lagging(_ reader: Reader) -> Bool {
    guard reader.queued >= 4 else { return false }
    // Delivery queues share the underlying Data. Include both the queued
    // and future bytes, even the block currently being written. Only an
    // explicit pair owns the 2 MiB reservation. Leave 512 KiB of headroom.
    let tail = Int64(expected) - reader.acknowledged
    return !paired || tail > 1536 << 10
  }

  // Called with the condition held. There must always be a live reader
  // ready to take the next block before any other reader may fall back.
  private func waitForCapacity() {
    while !completed && !aborted && !readers.isEmpty
      && readers.values.allSatisfy({ $0.queued >= 2 })
    {
      condition.wait()
    }
  }

  private func emit() -> Bool {
    condition.lock()
    waitForCapacity()
    // Opening and syncing the two local checkpoints may briefly skew
    // delivery even on a fast disk. Wait for an acknowledgement at the
    // existing limit without growing the buffer. A genuinely slow reader
    // still detaches and resumes conditionally from its own exact offset.
    if readers.count > 1 && (paired || grace.remaining > .zero) {
      if readers.values.contains(where: lagging) {
        #if DEBUG
          // Reproduce a cancellation in the unlocked interval of wait().
          if let probe = Self.beforeReaderWait {
            condition.unlock()
            probe()
            condition.lock()
          }
        #endif
        let start = ContinuousClock.now
        let limit = paired ? Duration.milliseconds(150) : grace.allowance(at: start)
        let until = Date().addingTimeInterval(limit / .seconds(1))
        while !completed && !aborted && readers.count > 1 && readers.values.contains(where: lagging)
        {
          if !condition.wait(until: until) || start.duration(to: .now) >= limit { break }
        }
        if !paired { grace.charge(start.duration(to: .now)) }
        // The leader can cancel while wait() releases the lock. A
        // remaining slow subscriber now controls the producer's pace.
        waitForCapacity()
      }
      if !paired { grace.delivered(at: .now) }
    }
    guard !completed, !aborted, !readers.isEmpty else {
      condition.unlock()
      return false
    }
    var targets = [(Int, Output)]()
    var delayed = [Output]()
    for (id, reader) in readers {
      if lagging(reader) {
        delayed.append(reader.output)
        readers[id] = nil
      } else {
        targets.append((id, reader.output))
        readers[id]?.queued += 1
      }
    }
    emitted += Int64(staging.count)
    condition.unlock()
    let data = staging
    staging = Data()
    for output in delayed { output.finish(throwing: ReaderBehind()) }
    for (id, output) in targets {
      if case .terminated = output.yield(data) { detach(id) }
    }
    return active
  }
  func receive(_ bytes: UnsafePointer<UInt8>?, count: Int) -> Bool {
    guard active else { return false }
    guard let bytes else { return true }
    guard count >= 0, !changed else { return false }
    var offset = 0
    if replay != nil {
      let input = UnsafeRawBufferPointer(start: bytes, count: count)
      guard let skip = replay?.consume(input) else {
        replayed = received
        changed = true
        return false
      }
      replayed += skip
      if replayed < received { return true }
      replay = nil
      offset = skip
    }
    guard count - offset <= expected - received else { return false }
    davHash?.update(bufferPointer: UnsafeRawBufferPointer(start: bytes, count: count))
    while offset < count {
      let limit = blockSize
      if staging.isEmpty {
        // A libcurl callback can cross a block boundary. Splitting that
        // input keeps the allocation at the requested capacity.
        staging = Data(capacity: min(limit, expected - received))
      }
      let length = min(limit - staging.count, count - offset)
      staging.append(bytes.advanced(by: offset), count: length)
      received += length
      offset += length
      // Retain the last block until libcurl confirms the transfer.
      if received < expected && staging.count == limit {
        guard emit() else { return false }
        if let allowance {
          let now = ContinuousClock.now
          if let lastBlock {
            window.observe(lastBlock.duration(to: now), available: allowance.available)
          }
          lastBlock = now
        }
      }
    }
    return true
  }
  func finish(_ error: Error? = nil) {
    if changed {
      close(Failure(L("Destino modificado."), 412))
      return
    }
    if let error {
      close(error)
      return
    }
    guard received == expected && replay == nil else {
      close(Failure(L("Leitura incompleta."), 502))
      return
    }
    if !staging.isEmpty { _ = emit() }
    close(nil)
  }
}

/// One extra transport at most per volume. Allocate it only for a long read
/// and close it at EOF. Metadata and other small requests keep their own lane.
final class BulkReader: @unchecked Sendable {
  private let lock = NSLock()
  struct Key: Equatable, Sendable {
    let volume: UUID
    let generation: UInt64
    let path: Data
    let version: Data
    let size: Int64
    let range: Range<Int64>
  }
  private var current: ReadPipe?
  private var waiting: [UUID: AsyncStream<Void>.Continuation] = [:]
  #if DEBUG
    var waitingCount: Int { lock.withLock { waiting.count } }
  #endif

  // No polling or worker thread while another full response is running.
  // Register under the same lock that retires it, and re-check the
  // session after registering so a concurrent reset cannot be missed.
  func waitIfBusy(control: DownloadControl?, check: () throws -> Void) async throws {
    let id = UUID()
    let (events, stream) = AsyncStream<Void>.makeStream()
    let busy = lock.withLock {
      guard current != nil else { return false }
      waiting[id] = stream
      return true
    }
    guard busy else { return }
    let previous = control?.setPhase(.waitingForReader)
    defer {
      if let previous { control?.setPhase(previous) }
      lock.withLock { waiting[id] = nil }
    }
    let registration = try control?.registerRead(id) { stream.finish() }
    defer { control?.unregisterRead(registration) }
    try check()
    for await _ in events {}
    try Task.checkCancellation()
    try control?.checkReading()
    try check()
  }
  private var sharing: Key?
  private var calls = 0, bytes: Int64 = 0
  var totals: (Int, Int64, Bool) {
    lock.withLock { (calls, bytes + (current?.published ?? 0), current != nil) }
  }
  var available: Bool { lock.withLock { current == nil } }
  func stop() {
    let (pipe, streams) = lock.withLock { (current, Array(waiting.values)) }
    pipe?.cancel()
    for stream in streams { stream.finish() }
  }
  func start(
    account: Account, path: String, entry: Entry, range: Range<Int64>,
    cloud: (any CloudReader)? = nil,
    health: TransportHealth = TransportHealth(), owner: UUID? = nil, generation: UInt64 = 0,
    companion: CompanionStream? = nil, allowance: CopyAllowance? = nil
  ) -> StreamTicket? {
    let key =
      entry.versioned && account.profile.kind.web
      ? owner.map {
        Key(
          volume: $0, generation: generation, path: Data(path.utf8),
          version: Data(entry.etag.utf8), size: entry.size, range: range)
      } : nil
    let ticket: StreamTicket?
    lock.lock()
    if let current {
      defer { lock.unlock() }
      guard companion == nil else { return nil }
      return key != nil && sharing == key ? current.subscribe() : nil
    }
    let pipe = ReadPipe(
      expected: range.count, version: entry.versioned ? entry.etag : "", paired: companion != nil,
      allowance: allowance, verifyDAVPrefix: account.profile.kind == .dav && entry.versioned)
    ticket = pipe.subscribe()
    if key != nil { companion?.attach(to: pipe) }
    current = pipe
    sharing = key
    calls += 1
    lock.unlock()
    DispatchQueue.global(qos: .userInitiated).async { [self] in
      let transport = Remote(account, health: health)
      var failure: Error?
      do {
        let headers = entry.versioned ? ["If-Match: " + entry.etag] : []
        func fetch(from offset: Int = 0) throws {
          if let cloud {
            try cloud.stream(path, entry: entry, range: range, to: pipe)
            return
          }
          try transport.call(
            account.profile.url(path), headers: headers,
            start: range.lowerBound + Int64(offset), count: range.count - offset,
            fullSize: entry.size, pipe: pipe)
        }
        do { try fetch() } catch let error as Failure
          where error.interrupted && account.profile.kind.web && entry.versioned
          && pipe.received > 0 && pipe.received < range.count && pipe.active
        {
          // S3 can resume at the pinned offset. WebDAV must additionally
          // match the prefix in the response that contains the new suffix.
          lock.withLock { calls += 1 }
          try fetch(from: pipe.retryOffset())
        }
      } catch { failure = error }
      if cloud != nil {
        health.record(
          .get, !pipe.active ? .cancelled : failure == nil ? .success : .failure,
          received: Int64(pipe.received))
      }
      transport.disconnect()
      let streams = lock.withLock {
        bytes += Int64(pipe.received) + Int64(pipe.replayed)
        current = nil
        sharing = nil
        defer { waiting.removeAll() }
        return Array(waiting.values)
      }
      for stream in streams { stream.finish() }
      pipe.finish(failure)
    }
    return ticket
  }
}

extension Storage {
  /// Only a managed copy needs to convert a button press into Swift
  /// cancellation. DiskReads will withdraw this waiter, leaving any
  /// other clients of the physical GET alone. Await cleanup even if the
  /// button was pressed between creating the task and registering it.
  private func copyBlock(
    _ control: DownloadControl?, _ read: @escaping @Sendable () async throws -> Data
  ) async throws -> Data {
    guard let control else { return try await read() }
    try control.checkReading()
    let task = Task {
      try control.checkReading()
      return try await read()
    }
    let registration: DownloadControl.Registration
    do {
      registration = try control.registerRead { task.cancel() }
    } catch {
      task.cancel()
      _ = await task.result
      throw error
    }
    defer { control.unregisterRead(registration) }
    let result = await withTaskCancellationHandler {
      await task.result
    } onCancel: {
      task.cancel()
    }
    try control.checkReading(since: registration)
    return try result.get()
  }

  func networkRead(_ path: String, entry: Entry, at: Int64, count: Int, session: UInt64? = nil)
    async throws -> Data
  {
    if entry.versioned && profile.kind.web {
      return try await networkReads.get(
        self, path: path, entry: entry, offset: Int(at), count: count, session: session)
    }
    return try await read(
      path, entry: entry, at: at, count: count, browsing: true, session: session)
  }

  func consume(
    _ path: String, entry: Entry, range: Range<Int64>, prepared: StreamTicket? = nil,
    allowCachedFallback: Bool = true, copyControl: DownloadControl? = nil, browsing: Bool = false,
    session: UInt64? = nil, singleDAV: Bool = false,
    body: (Data) async throws -> Void
  ) async throws {
    guard !entry.directory, range.lowerBound >= 0, range.upperBound <= entry.size else {
      throw Failure(L("Intervalo inválido."), 416)
    }
    if range.isEmpty { return }
    let token = session ?? sessionGeneration
    var offset = range.lowerBound
    // A pause or cancellation can arrive while the gate is opening the
    // paired stream. Release this ticket even if we never enter drain().
    do {
      try checkReadSession(token)
      try copyControl?.checkReading()
    } catch {
      prepared?.cancel()
      throw error
    }
    var stream = prepared
    let contiguous = singleDAV && profile.kind == .dav && entry.versioned
    if stream == nil && contiguous {
      if range.count <= NativeReadStage.block {
        let data = try await copyBlock(copyControl) { [self] in
          try await directDAVRead(
            path, entry: entry, range: range, browsing: browsing, session: token)
        }
        try Task.checkCancellation()
        try checkReadSession(token)
        try await body(data)
        try checkReadSession(token)
        return
      }
      stream = try await independentStream(
        path, entry: entry, range: range, browsing: browsing, session: token, control: copyControl)
    } else if stream == nil && range.count >= 2 << 20 {
      stream = try await openStream(
        path, entry: entry, range: range, session: token, managedCopy: copyControl != nil,
        browsing: browsing)
    }
    func drain(_ pipe: StreamTicket) async throws {
      defer { pipe.cancel() }
      let registration = try copyControl?.registerRead { pipe.cancel() }
      defer { copyControl?.unregisterRead(registration) }
      do {
        try checkReadSession(token)
        try await withTaskCancellationHandler {
          for try await part in pipe.stream {
            try checkReadSession(token)
            try Task.checkCancellation()
            try copyControl?.checkReading(since: registration)
            try await body(part)
            offset += Int64(part.count)
            pipe.acknowledge(part)
          }
          try Task.checkCancellation()
        } onCancel: {
          pipe.cancel()
        }
        guard offset == range.upperBound else { throw Failure(L("Leitura incompleta."), 502) }
        try checkReadSession(token)
      } catch {
        try checkReadSession(token)
        // A short pause may already have ended by the time the detached
        // reader sees cancellation. Re-enter through the resume checks.
        if error is CancellationError {
          try copyControl?.checkReading(since: registration)
        }
        throw error
      }
    }
    var behind = false
    if let pipe = stream {
      do {
        try await drain(pipe)
        return
      } catch is ReaderBehind {
        guard allowCachedFallback, entry.versioned, profile.kind.web else {
          throw Failure(L("Leitura incompleta."), 502)
        }
        behind = prepared != nil
        if behind { recordPairedReadFallback() }
        if contiguous {
          guard behind else { throw Failure(L("Leitura incompleta."), 502) }
          throw DAVReaderBehind()
        }
      }
    }
    try checkReadSession(token)
    if offset == range.upperBound { return }
    if !entry.versioned && profile.kind != .demo {
      // Never concatenate independent GETs without a version validator.
      // Longer competing streams must retry when the bulk lane is free.
      guard range.count <= 16 << 20 else { throw Failure(L("Leitura incompleta."), 503) }
      let data = try await copyBlock(copyControl) { [self] in
        try await read(
          path, entry: entry, at: range.lowerBound, count: range.count, checkVersion: true,
          browsing: browsing, session: token)
      }
      guard data.count == range.count else { throw Failure(L("Leitura incompleta."), 502) }
      try Task.checkCancellation()
      try checkReadSession(token)
      try await body(data)
    } else {
      while offset < range.upperBound {
        try Task.checkCancellation()
        try copyControl?.checkReading()
        try checkReadSession(token)
        // A paired reader may need to catch up after a local stall. Keep
        // making progress with bounded ranges while the other reader is
        // active. Once free, use a single conditional GET for the suffix.
        if behind, let copyControl, range.upperBound - offset >= 2 << 20, bulkAvailable {
          try await checkCopySource(path, entry: entry, session: token)
          try copyControl.checkReading()
          try checkReadSession(token)
          if let next = try await openStream(
            path, entry: entry, range: offset..<range.upperBound, session: token, independent: true
          ) {
            try await drain(next)
            return
          }
        }
        let length = min(
          offset == range.lowerBound ? 256 << 10 : 1 << 20, Int(range.upperBound - offset))
        let data = try await copyBlock(copyControl) { [self, offset] in
          try await networkRead(path, entry: entry, at: offset, count: length, session: token)
        }
        guard !data.isEmpty else { throw Failure(L("Leitura incompleta.")) }
        try Task.checkCancellation()
        try checkReadSession(token)
        try await body(data)
        offset += Int64(data.count)
      }
    }
    try Task.checkCancellation()
    try checkReadSession(token)
  }
}
