import Foundation
import Synchronization

/// Byte counters are snapshots. Keep a single pending sample while the
/// UI is busy, never a backlog of tasks or an outstanding timer per volume.
/// The caller owns one instance per destination and closes it on every exit.
package final class LatestUpdate<Value: Sendable>: Sendable {
  struct State {
    private var pending: Value?
    private var closed = false
    private var next: DispatchTime?

    mutating func submit(_ value: Value) -> (schedule: Bool, next: DispatchTime?) {
      guard !closed else { return (false, nil) }
      let first = pending == nil
      pending = value
      return (first, next)
    }

    mutating func take(
      closing: Bool, spacing: Int, now: @autoclosure () -> DispatchTime
    ) -> Value? {
      if closing { closed = true }
      if !closed, spacing > 0 { next = now() + .milliseconds(spacing) }
      defer { pending = nil }
      return pending
    }
  }
  private let state = Mutex(State())
  private let spacing: Int
  private let deliver: @MainActor @Sendable (Value) -> Void

  package init(
    spacingMS: Int = 0, _ deliver: @escaping @MainActor @Sendable (Value) -> Void
  ) {
    spacing = max(0, spacingMS)
    self.deliver = deliver
  }

  package func submit(_ value: Value) {
    let (schedule, next) = state.withLock { $0.submit(value) }
    guard schedule else { return }
    if let next, next > .now() {
      DispatchQueue.main.asyncAfter(deadline: next) { [weak self] in self?.drain(closing: false) }
    } else {
      DispatchQueue.main.async { [weak self] in self?.drain(closing: false) }
    }
  }

  /// Flush synchronously before recording the outcome or removing the
  /// row. An already scheduled callback cannot update a later transfer.
  @MainActor package func finish() { drain(closing: true) }

  @MainActor private func drain(closing: Bool) {
    let sample = state.withLock { $0.take(closing: closing, spacing: spacing, now: .now()) }
    if let sample { deliver(sample) }
  }
}

package typealias CopyUpdates = LatestUpdate<(Int64, Int64)>

extension LatestUpdate where Value == (Int64, Int64) {
  package convenience init(_ deliver: @escaping @MainActor @Sendable (Int64, Int64) -> Void) {
    self.init { pair in deliver(pair.0, pair.1) }
  }

  package func report(_ done: Int64, _ total: Int64) { submit((done, total)) }
}
