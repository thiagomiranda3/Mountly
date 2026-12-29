import Foundation
import Synchronization

/// Bound large in-flight disk responses across volumes, separately from
/// cached blocks. Wait on demand only. Never hold an OS thread or a lock
/// during I/O. Requests are admitted in order, even after a pressure event.
final class ImageTransfers: Sendable {
  final class Reservation: Sendable {
    private let pool: ImageTransfers
    private let bytes: Int
    fileprivate init(_ pool: ImageTransfers, bytes: Int) {
      self.pool = pool
      self.bytes = bytes
    }
    deinit { pool.release(bytes) }
  }

  private struct Waiter {
    let id: UUID
    let count: Int
    let continuation: CheckedContinuation<Void, Error>
  }
  private struct State {
    var limit: Int
    var active = 0
    var peak = 0
    var waiting = [Waiter]()

    mutating func admit(_ count: Int) -> Bool {
      // A pressure change can leave a single previously queued batch
      // larger than the new limit. That batch has to run by itself.
      guard active == 0 || count <= limit - active else { return false }
      active += count
      peak = max(peak, active)
      return true
    }
    mutating func drain() -> [Waiter] {
      var ready = [Waiter]()
      while let item = waiting.first, admit(item.count) {
        ready.append(waiting.removeFirst())
      }
      return ready
    }
  }
  private let normal: Int
  private let state: Mutex<State>

  init(bytes: Int) {
    normal = max(8 << 20, min(bytes, 24 << 20))
    state = Mutex(State(limit: normal))
  }
  func adjust(_ event: DispatchSource.MemoryPressureEvent) {
    let ready = state.withLock { s -> [Waiter] in
      if event.contains(.critical) {
        s.limit = 2 << 20
      } else if event.contains(.warning) {
        s.limit = min(normal, 8 << 20)
      } else if event.contains(.normal) {
        s.limit = normal
      }
      return s.drain()
    }
    for waiter in ready { waiter.continuation.resume() }
  }

  func reserve(_ count: Int) async throws -> Reservation {
    try Task.checkCancellation()
    if state.withLock({ $0.waiting.isEmpty && $0.admit(count) }) {
      return Reservation(self, bytes: count)
    }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        let admitted = state.withLock { s -> Bool? in
          if Task.isCancelled { return nil }
          if s.waiting.isEmpty && s.admit(count) { return true }
          s.waiting.append(Waiter(id: id, count: count, continuation: c))
          return false
        }
        switch admitted {
        case true?: c.resume()
        case nil: c.resume(throwing: CancellationError())
        case false?: break
        }
      }
    } onCancel: {
      self.cancel(id)
    }
    let reservation = Reservation(self, bytes: count)
    try Task.checkCancellation()
    return reservation
  }

  private func cancel(_ id: UUID) {
    let (removed, ready) = state.withLock { s -> (Waiter?, [Waiter]) in
      guard let i = s.waiting.firstIndex(where: { $0.id == id }) else { return (nil, []) }
      let item = s.waiting.remove(at: i)
      return (item, s.drain())
    }
    removed?.continuation.resume(throwing: CancellationError())
    for waiter in ready { waiter.continuation.resume() }
  }
  private func release(_ count: Int) {
    let ready = state.withLock { s in
      s.active -= count
      return s.drain()
    }
    for waiter in ready { waiter.continuation.resume() }
  }
  var usage: (active: Int, peak: Int, limit: Int, waiting: Int) {
    state.withLock { ($0.active, $0.peak, $0.limit, $0.waiting.count) }
  }
}
