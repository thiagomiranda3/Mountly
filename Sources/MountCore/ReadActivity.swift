import CryptoKit
import Foundation
import Synchronization

/// Demand at the mounted-volume boundary. Repeated reads count again, including
/// those served from RAM or offline storage. This says nothing about the
/// destination of a copy, which only the calling app can confirm.
package final class ReadActivity: Sendable {
  package struct Item: Sendable, Identifiable {
    package let id: UUID
    package let path: String
    package let last: ContinuousClock.Instant
    package let bytes: Int64
    package let bytesPerSecond: Double?
  }
  package struct Snapshot: Sendable {
    package let total: Item
    package let items: [Item]
  }

  /// The native client has not received a response yet. A range request
  /// can be much smaller than the source file, even during a Finder copy.
  package struct Preparation: Identifiable, Sendable, Equatable {
    package enum Phase: Sendable, Equatable {
      case loading(Int64)
      case verifying(Double)
    }
    package let id = UUID()
    package let path: String?
    package let length: Int64
    package fileprivate(set) var phase: Phase

    package init(path: String?, length: Int64, phase: Phase = .loading(0)) {
      self.path = path
      self.length = length
      self.phase = phase
    }
  }

  // Bound memory even if a client reads thousands of unavailable items.
  // No timers, full paths, credentials or server messages in this list.
  static let interruptionLimit = 16

  /// Keep recent failed source reads in memory. Neither destination
  /// errors nor Finder cancellations can be inferred from that event.
  package struct Interruption: Identifiable, Sendable {
    package enum Cause: Sendable {
      case changed, missing, access, unavailable, unverified, space, earlier
    }
    package let id = UUID()
    package let date: Date
    package let filename: String?
    package let cause: Cause
    package let attributes: Bool

    fileprivate let pathID: Data?

    package func matches(_ path: String) -> Bool {
      guard let filename, let pathID, path.remoteName?.utf8.elementsEqual(filename.utf8) == true
      else { return false }
      return pathID == Data(SHA256.hash(data: Data(path.utf8)))
    }

    /// A single batch can contain multiple failures with the same
    /// basename. Hash a candidate path at most once, only on a name hit.
    package static func contains(_ path: String, in issues: [Self]) -> Bool {
      guard !issues.isEmpty, let leaf = path.remoteName,
        issues.contains(where: { $0.filename?.utf8.elementsEqual(leaf.utf8) == true })
      else { return false }
      let digest = Data(SHA256.hash(data: Data(path.utf8)))
      return issues.contains { $0.pathID == digest }
    }

    package init(
      date: Date, filename: String?, cause: Cause, path: String? = nil, attributes: Bool = false
    ) {
      self.attributes = attributes
      pathID = filename == nil ? nil : path.map { Data(SHA256.hash(data: Data($0.utf8))) }
      self.date = date
      self.filename = filename
      self.cause = cause
    }
  }

  private struct Burst: Sendable {
    let id = UUID()
    var last: ContinuousClock.Instant
    var bytes: Int64 = 0
    var rate = TransferRate()

    mutating func add(_ count: Int, _ now: ContinuousClock.Instant) {
      if now - last >= .seconds(6) { self = Burst(last: now) }
      last = now
      bytes += min(Int64(count), Int64.max - bytes)
      rate.observe(bytes, at: now)
    }
    func item(_ name: String, _ now: ContinuousClock.Instant) -> Item? {
      guard now - last < .seconds(6) else { return nil }
      return Item(
        id: id, path: name, last: last, bytes: bytes,
        bytesPerSecond: now - last < .seconds(2) ? rate.bytesPerSecond : nil)
    }
  }
  private struct State {
    var total: Burst?
    var epoch: UInt64 = 0
    var preparing = [Preparation]()
    var nextProgress: ContinuousClock.Instant?
    var interruptions = [Interruption]()
    // Ordered from most to least recently read. A sequential read needs
    // only a byte comparison with the first path, no hashing or new buffer.
    var files = [(name: String, burst: Burst)]()
    var warnings = [UUID: AsyncStream<Void>.Continuation]()
    var listeners = [UUID: AsyncStream<Void>.Continuation]()
    var nextNotice: ContinuousClock.Instant?
    #if DEBUG || MOUNTLY_BENCH
      var probe: Probe<@Sendable (String, Int64, Int) -> Void>?
      var request: Probe<@Sendable (Range<Int64>) -> Void>?
    #endif
  }
  private let state = Mutex(State())
  #if DEBUG || MOUNTLY_BENCH
    // Return a stable reference from the lock. Hooks may inspect the
    // session or meter themselves, and never run under the meter lock.
    private final class Probe<Body: Sendable>: Sendable {
      let body: Body
      init(_ body: Body) { self.body = body }
    }
    func observeRequests(_ body: @escaping @Sendable (Range<Int64>) -> Void) {
      state.withLock { $0.request = Probe(body) }
    }
    func requested(_ interval: Range<Int64>) {
      state.withLock { $0.request }?.body(interval)
    }
    func observeRanges(_ body: (@Sendable (String, Int64, Int) -> Void)?) {
      state.withLock { $0.probe = body.map(Probe.init) }
    }
  #endif

  // A committed native reply can finish after a volume is retired. The
  // client must receive all its bytes but the new meter must stay clean.
  var epoch: UInt64 { state.withLock { $0.epoch } }
  package var preparations: [Preparation] { state.withLock { $0.preparing } }

  func beginPreparation(_ path: String?, length: Int64, epoch: UInt64) -> UUID? {
    guard length > 0 else { return nil }
    let name = path.flatMap {
      $0.utf8.count <= 4096 ? String(decoding: Array($0.utf8), as: UTF8.self) : nil
    }
    let work = Preparation(path: name, length: length)
    let sinks: [AsyncStream<Void>.Continuation]? = state.withLock { value in
      guard epoch == value.epoch, value.preparing.count < 8 else { return nil }
      value.preparing.append(work)
      return Array(value.listeners.values)
    }
    guard let sinks else { return nil }
    for sink in sinks { sink.yield(()) }
    return work.id
  }

  func advancePreparation(
    _ id: UUID?, to phase: Preparation.Phase, now: ContinuousClock.Instant = .now
  ) {
    guard let id else { return }
    let sinks: [AsyncStream<Void>.Continuation]? = state.withLock { value in
      guard let index = value.preparing.firstIndex(where: { $0.id == id }) else { return nil }
      let job = value.preparing[index]
      let changed: Bool
      switch (job.phase, phase) {
      case (.loading(let old), .loading(let done)) where done > old && done <= job.length:
        changed = false
      case (.loading(let done), .verifying(0)) where done == job.length:
        changed = true
      case (.verifying(let old), .verifying(let fraction)) where fraction > old && fraction <= 1:
        changed = false
      default: return nil
      }
      value.preparing[index].phase = phase
      guard !value.listeners.isEmpty, changed || now >= value.nextProgress ?? now else {
        return nil
      }
      value.nextProgress = now + .milliseconds(250)
      return Array(value.listeners.values)
    }
    if let sinks { for sink in sinks { sink.yield(()) } }
  }

  func endPreparation(_ id: UUID?) {
    guard let id else { return }
    let sinks = state.withLock { value -> [AsyncStream<Void>.Continuation] in
      guard let index = value.preparing.firstIndex(where: { $0.id == id }) else { return [] }
      value.preparing.remove(at: index)
      if value.preparing.isEmpty { value.nextProgress = nil }
      return Array(value.listeners.values)
    }
    for sink in sinks { sink.yield(()) }
  }

  func received(
    _ path: String, at offset: Int64, count: Int, epoch: UInt64? = nil,
    now: ContinuousClock.Instant = .now
  ) {
    guard count > 0, offset >= 0 else { return }
    #if DEBUG || MOUNTLY_BENCH
      var probe: Probe<@Sendable (String, Int64, Int) -> Void>?
    #endif
    let updates: [AsyncStream<Void>.Continuation]? = state.withLock { value in
      if let epoch, value.epoch != epoch { return nil }
      let now = max(value.total?.last ?? now, now)
      #if DEBUG || MOUNTLY_BENCH
        probe = value.probe
      #endif
      // Keep memory bounded even for a tree with very long names. Never
      // retain a substring backed by a listing or a large request buffer.
      if value.total == nil { value.total = Burst(last: now) }
      value.total?.add(count, now)
      if path.utf8.count <= 4096 {
        if let index = value.files.firstIndex(where: { $0.name.utf8.elementsEqual(path.utf8) }) {
          if index > 0 {
            let latest = value.files.remove(at: index)
            value.files.insert(latest, at: 0)
          }
        } else {
          if value.files.count == 8 { value.files.removeLast() }
          let name = String(decoding: Array(path.utf8), as: UTF8.self)
          value.files.insert((name, Burst(last: now)), at: 0)
        }
        value.files[0].burst.add(count, now)
      }
      if !value.listeners.isEmpty, now >= value.nextNotice ?? now {
        value.nextNotice = now + .milliseconds(250)
        return Array(value.listeners.values)
      }
      return nil
    }
    #if DEBUG || MOUNTLY_BENCH
      probe?.body(path, offset, count)
    #endif
    if let updates { for sink in updates { sink.yield(()) } }
  }

  package var interruptions: [Interruption] { state.withLock { $0.interruptions } }
  package var interruption: Interruption? { state.withLock { $0.interruptions.first } }

  func failed(
    _ path: String?, error: Error, date: Date = .now, attributes: Bool = false, epoch: UInt64? = nil
  ) {
    // NWConnection errors belong to the local consumer. Finder closes
    // speculative requests during seeks and cancellations. Only surface
    // a known Mountly source failure. Never retain a URL or server message.
    guard let failure = error as? Failure else { return }
    let cause: Interruption.Cause
    switch failure.status {
    case 401, 403: cause = .access
    case 404, 410: cause = .missing
    case 412: cause = .changed
    case 507: cause = .space
    case 408, 429, 503, 504: cause = .unavailable
    default: cause = failure.interrupted ? .unavailable : .unverified
    }
    var name: String?
    if let path, path.utf8.count <= 4096, let leaf = path.remoteName {
      if validComponent(leaf) { name = leaf }
    }
    let item = Interruption(
      date: date, filename: name, cause: cause, path: path, attributes: attributes)
    let sinks = state.withLock { value -> [AsyncStream<Void>.Continuation] in
      if let epoch, epoch != value.epoch { return [] }
      if let index = value.interruptions.firstIndex(where: {
        $0.cause != .earlier && $0.pathID == item.pathID && $0.attributes == attributes
          && ($0.filename ?? "").utf8.elementsEqual((item.filename ?? "").utf8)
      }) {
        let previous = value.interruptions[index]
        if previous.cause == cause && abs(date.timeIntervalSince(previous.date)) < 1 { return [] }
        value.interruptions.remove(at: index)
      }
      value.interruptions.insert(item, at: 0)
      let limit = Self.interruptionLimit
      if value.interruptions.count > limit && value.interruptions[limit].cause != .earlier {
        value.interruptions.removeSubrange(limit...)
        value.interruptions.append(Interruption(date: date, filename: nil, cause: .earlier))
      }
      return Array(value.listeners.values) + Array(value.warnings.values)
    }
    for sink in sinks { sink.yield(()) }
  }

  package func dismiss(_ id: UUID) {
    let sinks = state.withLock { value -> [AsyncStream<Void>.Continuation] in
      guard let index = value.interruptions.firstIndex(where: { $0.id == id }) else { return [] }
      value.interruptions.remove(at: index)
      return Array(value.listeners.values) + Array(value.warnings.values)
    }
    for sink in sinks { sink.yield(()) }
  }

  package func snapshot(now: ContinuousClock.Instant = .now) -> Snapshot? {
    state.withLock { value in
      guard let total = value.total?.item("", now) else {
        value.total = nil
        value.files.removeAll()
        return nil
      }
      let items = value.files.compactMap { $0.burst.item($0.name, now) }
      return Snapshot(total: total, items: items)
    }
  }

  /// Retire recent paths on idle. Retain a bounded list of interrupted
  /// reads until dismissal, ejection or invalidation of the session.
  func retire(unlessNewerThan cutoff: ContinuousClock.Instant? = nil) {
    for sink in reset(unlessNewerThan: cutoff) { sink.yield(()) }
  }

  // A session change resets the meter while holding the generation
  // lock. Return the listeners so the caller can notify after unlocking.
  func reset(unlessNewerThan cutoff: ContinuousClock.Instant? = nil)
    -> [AsyncStream<Void>.Continuation]
  {
    state.withLock { value in
      if let cutoff {
        guard let last = value.total?.last, last <= cutoff else { return [] }
      } else {
        value.epoch &+= 1
        guard value.total != nil || !value.interruptions.isEmpty || !value.preparing.isEmpty else {
          return []
        }
        value.preparing.removeAll()
        value.nextProgress = nil
        value.interruptions.removeAll()
      }
      value.total = nil
      value.files.removeAll()
      value.nextNotice = nil
      return Array(value.listeners.values) + (cutoff == nil ? Array(value.warnings.values) : [])
    }
  }

  #if DEBUG || MOUNTLY_BENCH
    package func failAttributeReadForTesting(_ path: String) {
      failed(path, error: Failure("Test", 412), attributes: true)
    }

    var listenerCount: Int { state.withLock { $0.listeners.count } }
  #endif

  /// The Finder only needs failure and dismissal events. Normal reads and
  /// burst retirement never wake the extension.
  package func warningEvents() -> AsyncStream<Void> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { sink in
      let id = UUID()
      sink.onTermination = { [weak self] _ in
        self?.state.withLock { value in value.warnings[id] = nil }
      }
      state.withLock { value in value.warnings[id] = sink }
    }
  }

  /// Views subscribe only while visible. No periodic callbacks on the mount.
  package func events() -> AsyncStream<Void> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { sink in
      let id = UUID()
      sink.onTermination = { [weak self] _ in
        self?.state.withLock { value in value.listeners[id] = nil }
      }
      let active = state.withLock { value in
        value.listeners[id] = sink
        return value.total != nil || !value.interruptions.isEmpty || !value.preparing.isEmpty
      }
      if active { sink.yield(()) }
    }
  }
}
