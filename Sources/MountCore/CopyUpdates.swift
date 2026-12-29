import Foundation
import Synchronization

/// Byte counters are snapshots. Keep a single pending sample while the
/// UI is busy, never a backlog of tasks or an outstanding timer per volume.
/// The caller owns one instance per destination and closes it on every exit.
package final class CopyUpdates: Sendable {
  private struct State {
    var pending: (Int64, Int64)?
    var closed = false
  }
  private let state = Mutex(State())
  private let deliver: @MainActor @Sendable (Int64, Int64) -> Void

  package init(_ deliver: @escaping @MainActor @Sendable (Int64, Int64) -> Void) {
    self.deliver = deliver
  }

  package func report(_ done: Int64, _ total: Int64) {
    let schedule = state.withLock { state in
      guard !state.closed else { return false }
      let first = state.pending == nil
      state.pending = (done, total)
      return first
    }
    if schedule {
      DispatchQueue.main.async { [weak self] in self?.drain(closing: false) }
    }
  }

  /// Flush synchronously before recording the outcome or removing the
  /// row. An already scheduled callback cannot update a later transfer.
  @MainActor package func finish() { drain(closing: true) }

  @MainActor private func drain(closing: Bool) {
    let sample = state.withLock { state in
      if closing { state.closed = true }
      defer { state.pending = nil }
      return state.pending
    }
    if let sample { deliver(sample.0, sample.1) }
  }
}
