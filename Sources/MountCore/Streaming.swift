import CMount
import Foundation

/// The producer lives on a dedicated GCD queue, never on a cooperative Swift
/// executor. At most two outstanding chunks plus the producer's current chunk.
/// A slow disk, Finder or a cancelled consumer cannot create an unbounded queue.
final class ReadPipe: @unchecked Sendable {
  static let receiver: receive_fn = { context, ptr, len in
    guard let context else { return 0 }
    return Unmanaged<ReadPipe>.fromOpaque(context).takeUnretainedValue().receive(ptr, count: len)
      ? 1 : 0
  }
  let stream: AsyncThrowingStream<Data, Error>
  private let output: AsyncThrowingStream<Data, Error>.Continuation
  private let condition = NSCondition()
  private var outstanding = 0, aborted = false
  private var emitted: Int64 = 0
  var published: Int64 { condition.withLock { emitted } }
  // Producer only
  private var staging = Data()
  private let expected: Int
  private(set) var received = 0
  let version: String
  init(expected: Int, version: String = "") {
    self.version = version
    self.expected = expected
    (stream, output) = AsyncThrowingStream.makeStream(of: Data.self, throwing: Error.self)
  }
  var active: Bool { condition.withLock { !aborted } }
  func cancel() {
    condition.withLock {
      aborted = true
      condition.broadcast()
    }
    output.finish(throwing: CancellationError())
  }
  func acknowledge() {
    condition.withLock {
      outstanding -= 1
      condition.signal()
    }
  }
  private func emit() -> Bool {
    condition.lock()
    while outstanding >= 2 && !aborted { condition.wait() }
    if aborted {
      condition.unlock()
      return false
    }
    outstanding += 1
    emitted += Int64(staging.count)
    condition.unlock()
    let data = staging
    staging = Data()
    if case .terminated = output.yield(data) { return false }
    return true
  }
  func receive(_ bytes: UnsafePointer<UInt8>?, count: Int) -> Bool {
    guard active else { return false }
    guard let bytes else { return true }
    guard count <= expected - received else { return false }
    staging.append(bytes, count: count)
    received += count
    // Retain the last chunk until libcurl confirms the transfer.
    if received < expected && staging.count >= 128 << 10 { return emit() }
    return true
  }
  func finish(_ error: Error? = nil) {
    if let error {
      output.finish(throwing: error)
      return
    }
    guard received == expected else {
      output.finish(throwing: Failure(L("Leitura incompleta."), 502))
      return
    }
    if !staging.isEmpty { _ = emit() }
    output.finish()
  }
}

/// One extra transport at most per volume. Allocate it only for a long read
/// and close it at EOF. Metadata and other small requests keep their own lane.
final class BulkReader: @unchecked Sendable {
  private let lock = NSLock()
  private var current: ReadPipe?
  private var calls = 0, bytes: Int64 = 0
  var totals: (Int, Int64, Bool) {
    lock.withLock { (calls, bytes + (current?.published ?? 0), current != nil) }
  }
  func stop() { lock.withLock { current }?.cancel() }
  func start(
    account: Account, path: String, entry: Entry, range: Range<Int64>, cloud: Rclone? = nil,
    health: TransportHealth = TransportHealth()
  ) -> ReadPipe? {
    let pipe = ReadPipe(expected: range.count, version: entry.versioned ? entry.etag : "")
    let acquired = lock.withLock {
      guard current == nil else { return false }
      current = pipe
      calls += 1
      return true
    }
    if !acquired { return nil }
    DispatchQueue.global(qos: .userInitiated).async { [self] in
      let transport = Remote(account, health: health)
      var failure: Error?
      do {
        let headers = entry.versioned ? ["If-Match: " + entry.etag] : []
        func fetch() throws {
          if let cloud {
            try cloud.stream(path, range: range, to: pipe)
            return
          }
          try transport.call(
            account.profile.url(path), headers: headers,
            start: range.lowerBound + Int64(pipe.received), count: range.count - pipe.received,
            fullSize: entry.size, pipe: pipe)
        }
        do { try fetch() } catch let error as Failure
          where error.interrupted && account.profile.kind.web && entry.versioned
          && pipe.received > 0 && pipe.received < range.count && pipe.active
        {
          // Retry once. The next response must prove both its version and offset.
          lock.withLock { calls += 1 }
          try fetch()
        }
      } catch { failure = error }
      if cloud != nil {
        health.record(
          .get, !pipe.active ? .cancelled : failure == nil ? .success : .failure,
          received: Int64(pipe.received))
      }
      transport.disconnect()
      lock.withLock {
        bytes += Int64(pipe.received)
        current = nil
      }
      pipe.finish(failure)
    }
    return pipe
  }
}

extension Storage {
  func consume(
    _ path: String, entry: Entry, range: Range<Int64>,
    body: (Data) async throws -> Void
  ) async throws {
    guard !entry.directory, range.lowerBound >= 0, range.upperBound <= entry.size else {
      throw Failure(L("Intervalo inválido."), 416)
    }
    if range.isEmpty { return }
    let token = sessionGeneration
    if range.count >= 2 << 20, let pipe = try await openStream(path, entry: entry, range: range) {
      defer { pipe.cancel() }
      do {
        try checkReadSession(token)
        try await withTaskCancellationHandler {
          for try await part in pipe.stream {
            try checkReadSession(token)
            try Task.checkCancellation()
            try await body(part)
            pipe.acknowledge()
          }
          try Task.checkCancellation()
        } onCancel: {
          pipe.cancel()
        }
      } catch {
        try checkReadSession(token)
        throw error
      }
    } else if !entry.versioned && profile.kind != .demo {
      // Never concatenate independent GETs without a version validator.
      // Longer competing streams must retry when the bulk lane is free.
      guard range.count <= 16 << 20 else { throw Failure(L("Leitura incompleta."), 503) }
      let data = try await read(
        path, entry: entry, at: range.lowerBound, count: range.count, checkVersion: true)
      guard data.count == range.count else { throw Failure(L("Leitura incompleta."), 502) }
      try checkReadSession(token)
      try await body(data)
    } else {
      var offset = range.lowerBound
      while offset < range.upperBound {
        try checkReadSession(token)
        let length = min(
          offset == range.lowerBound ? 256 << 10 : 1 << 20, Int(range.upperBound - offset))
        let data = try await read(path, entry: entry, at: offset, count: length)
        guard !data.isEmpty else { throw Failure(L("Leitura incompleta.")) }
        try checkReadSession(token)
        try await body(data)
        offset += Int64(data.count)
      }
    }
    try checkReadSession(token)
  }
}
