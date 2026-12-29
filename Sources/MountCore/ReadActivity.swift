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
    // Ordered from most to least recently read. A sequential read needs
    // only a byte comparison with the first path, no hashing or new buffer.
    var files = [(name: String, burst: Burst)]()
    var listeners = [UUID: AsyncStream<Void>.Continuation]()
    var nextNotice: ContinuousClock.Instant?
    #if DEBUG || MOUNTLY_BENCH
      var probe: (@Sendable (String, Int64, Int) -> Void)?
      var request: (@Sendable (Range<Int64>) -> Void)?
    #endif
  }
  private let state = Mutex(State())
  #if DEBUG || MOUNTLY_BENCH
    func observeRequests(_ body: @escaping @Sendable (Range<Int64>) -> Void) {
      state.withLock { $0.request = body }
    }
    func requested(_ interval: Range<Int64>) {
      state.withLock { $0.request }?(interval)
    }
    func observeRanges(_ body: (@Sendable (String, Int64, Int) -> Void)?) {
      state.withLock { $0.probe = body }
    }
  #endif

  func received(_ path: String, at offset: Int64, count: Int, now: ContinuousClock.Instant = .now) {
    guard count > 0, offset >= 0 else { return }
    let updates: [AsyncStream<Void>.Continuation]? = state.withLock { value in
      let now = max(value.total?.last ?? now, now)
      #if DEBUG || MOUNTLY_BENCH
        value.probe?(path, offset, count)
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
    if let updates { for sink in updates { sink.yield(()) } }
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

  /// Release names with the existing idle callback, on eject or when the
  /// session is invalidated. Do not create a second timer per volume.
  func retire(unlessNewerThan cutoff: ContinuousClock.Instant? = nil) {
    let sinks = state.withLock { value -> [AsyncStream<Void>.Continuation] in
      guard let last = value.total?.last, cutoff.map({ last <= $0 }) ?? true else { return [] }
      value.total = nil
      value.files.removeAll()
      value.nextNotice = nil
      return Array(value.listeners.values)
    }
    for sink in sinks { sink.yield(()) }
  }

  #if DEBUG || MOUNTLY_BENCH
    var listenerCount: Int { state.withLock { $0.listeners.count } }
  #endif

  /// Views subscribe only while visible. No periodic callbacks on the mount.
  package func events() -> AsyncStream<Void> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { sink in
      let id = UUID()
      sink.onTermination = { [weak self] _ in
        self?.state.withLock { value in value.listeners[id] = nil }
      }
      let active = state.withLock { value in
        value.listeners[id] = sink
        return value.total != nil
      }
      if active { sink.yield(()) }
    }
  }
}
