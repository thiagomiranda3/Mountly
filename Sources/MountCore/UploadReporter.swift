import Foundation
import Synchronization

/// These bytes are processed on the Mac. They must never contribute to a
/// network rate or make a file appear sent before the server has received it.
package struct UploadPreparation: Sendable, Equatable {
  package enum Phase: Int, Sendable {
    case receiving
    case saving
    case checkingSource
    case copyingSnapshot
    case checkingSnapshot
    case checkingDestination
  }
  package let phase: Phase
  package let bytes: Int64
  package let total: Int64?

  package init(phase: Phase, bytes: Int64, total: Int64?) {
    self.phase = phase
    self.bytes = bytes
    self.total = total
  }
}

package enum UploadSample: Sendable, Equatable {
  case preparing(UploadPreparation)
  case sending(Int64, Int64)
}

/// One instance per transfer. Fast local jobs do not emit any extra events.
/// Called directly from byte counters, with no timer or idle task.
package final class UploadReporter: Sendable {
  struct Step: Sendable {
    fileprivate let owner: UploadReporter
    fileprivate let phase: UploadPreparation.Phase

    func update(_ bytes: Int64, of total: Int64?, at now: ContinuousClock.Instant = .now) {
      owner.prepare(phase, bytes, total, now)
    }
  }

  private struct State {
    var last: ContinuousClock.Instant
    var sent: Int64?
    var prior: UploadPreparation?
  }
  private let state: Mutex<State>
  private let deliver: @Sendable (UploadSample) -> Void

  package init(
    start: ContinuousClock.Instant = .now,
    _ deliver: @escaping @Sendable (UploadSample) -> Void
  ) {
    state = Mutex(State(last: start))
    self.deliver = deliver
  }

  func step(_ phase: UploadPreparation.Phase) -> Step {
    Step(owner: self, phase: phase)
  }

  private func prepare(
    _ phase: UploadPreparation.Phase, _ bytes: Int64, _ total: Int64?,
    _ now: ContinuousClock.Instant
  ) {
    guard bytes >= 0, total.map({ $0 >= bytes }) ?? true else { return }
    let sample = UploadPreparation(phase: phase, bytes: bytes, total: total)
    let emit = state.withLock { state in
      guard state.sent == nil, now - state.last >= .milliseconds(250) else { return false }
      if let prior = state.prior {
        guard prior.phase.rawValue <= phase.rawValue,
          prior.phase != phase || (prior.bytes < bytes && total == prior.total)
        else { return false }
      }
      state.prior = sample
      state.last = now
      return true
    }
    if emit { deliver(.preparing(sample)) }
  }

  func sender(size: Int64) -> @Sendable (Int64) -> Void {
    { [self] bytes in
      guard bytes >= 0, bytes <= size else { return }
      let emit = state.withLock { state in
        if let prior = state.sent, bytes <= prior { return false }
        state.sent = bytes
        return true
      }
      if emit { deliver(.sending(bytes, size)) }
    }
  }
}
