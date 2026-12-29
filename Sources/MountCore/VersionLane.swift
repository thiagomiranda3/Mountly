import CMount
import Foundation
import Synchronization

/// Historical S3 downloads already require one request per range. Never split
/// a streaming current-version GET or increase the number of billable requests.
struct VersionWindow {
  static let block = 1 << 20
  private(set) var single: Duration?
  private(set) var backedOff = false

  func allowsPair(remaining: Int64, bandwidth: Int, memoryOK: Bool) -> Bool {
    guard !backedOff, memoryOK, bandwidth == 0, remaining >= 2 * Self.block,
      let single
    else { return false }
    return single >= .milliseconds(8)
  }

  mutating func observe(_ elapsed: Duration, paired: Bool) {
    if paired, let single {
      // Stop opening parallel ranges when two requests take almost as
      // long as doing the same work sequentially.
      if elapsed >= single * 1.8 { backedOff = true }
    } else {
      single = elapsed
    }
  }
}

/// Account for traffic on temporary handles and let the disk keep the
/// volume queue while a foreground read is in flight or just finished.
struct RangeTraffic {
  var requests = 0
  var bytes: Int64 = 0
  var active = 0
  private var foreground = 0
  private var last: ContinuousClock.Instant?

  mutating func beginRead() { foreground += 1 }
  mutating func endRead(now: ContinuousClock.Instant = .now) {
    foreground -= 1
    last = now
  }

  func needsQueue(now: ContinuousClock.Instant = .now) -> Bool {
    foreground > 0 || last.map { now - $0 < .milliseconds(300) } == true
  }
}

/// A registry owns no sockets. Each channel stays on its serial queue
/// and unregisters synchronously before it can be disconnected or reused.
struct VersionWaiters: ~Copyable, Sendable {
  struct Waiting: @unchecked Sendable {
    let handle: OpaquePointer
  }
  private let active = Mutex<[Waiting]>([])

  func add(_ handle: OpaquePointer) {
    active.withLock { $0.append(Waiting(handle: handle)) }
  }

  func remove(_ handle: OpaquePointer) {
    active.withLock { $0.removeAll { $0.handle == handle } }
  }

  #if DEBUG
    var count: Int { active.withLock { $0.count } }
  #endif

  func wake() {
    active.withLock { requests in
      for request in requests { channel_wake(request.handle) }
    }
  }
}

/// One context per historical download. Both queues, including already
/// enqueued ranges, remain bound to the original volume and cancellation.
final class VersionRead: Sendable {
  let revision: S3Revision
  let session: Storage.ReadSession
  let control: DownloadControl

  init(_ revision: S3Revision, on storage: Storage, generation: UInt64, control: DownloadControl) {
    self.revision = revision
    session = Storage.ReadSession(owner: storage, generation: generation)
    self.control = control
  }

  func begin(_ handle: OpaquePointer) {
    session.owner.versionWaiters.add(handle)
    control.versionWaiters.add(handle)
  }

  func end(_ handle: OpaquePointer) {
    control.versionWaiters.remove(handle)
    session.owner.versionWaiters.remove(handle)
  }

  func check() throws {
    try control.checkCancelled()
    try session.check()
  }

  func perform(_ work: () async throws -> Data) async throws -> Data {
    try await withTaskCancellationHandler {
      try check()
      let data = try await work()
      try check()
      return data
    } onCancel: {
      self.control.cancel()
    }
  }

  func read(from remote: Remote, offset: Int64, count: Int) throws -> Data {
    try check()
    return try remote.versionData(revision, offset: offset, count: count, watch: self)
  }
}

final class VersionLane: @unchecked Sendable {
  private let permit: AuxiliaryRead
  private let remote: Remote
  private let queue = DispatchQueue(label: "Mountly.version", qos: .utility)

  init?(account: Account, health: TransportHealth) {
    let p = account.profile
    guard p.kind == .s3, let permit = AuxiliaryRead(p) else { return nil }
    self.permit = permit
    remote = Remote(account, health: health)
  }

  func read(_ version: VersionRead, offset: Int64, count: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        let result = version.session.owner.countAuxiliary(remote) {
          Result { try version.read(from: remote, offset: offset, count: count) }
        }
        continuation.resume(with: result)
      }
      #if DEBUG
        Storage.readEnqueued?()
      #endif
    }
  }
}
