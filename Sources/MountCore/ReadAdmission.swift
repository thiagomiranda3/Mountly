import Foundation
import Synchronization

/// Finder can enqueue a read while the volume is still checking the write
/// preconditions. When publication starts, those reads need the same chance
/// to use the auxiliary connection as a request that just arrived.
///
/// Each queued operation has exactly one owner: the volume, the transition
/// or cancellation. Taking the ticket ends its eligibility for redirection.
/// Nothing can interrupt or repeat an operation once it starts.
final class ReadAdmission: Sendable {
  enum Outcome<Value: Sendable>: Sendable {
    case value(Value)
    case reconsider
  }

  private final class Ticket: Sendable {}
  private enum Turn { case start, reconsider, cancel }
  private typealias Pending = @Sendable (Turn) -> Void
  private struct State {
    var upload: UploadReads?
    var waiting: [ObjectIdentifier: Pending] = [:]
  }
  private let state = Mutex(State())

  var current: UploadReads? { state.withLock { $0.upload } }

  func set(_ upload: UploadReads?) {
    wake { $0.upload = upload }
  }

  func sessionChanged() {
    wake { _ in }
  }

  private func wake(_ change: (inout State) -> Void) {
    let pending = state.withLock {
      change(&$0)
      let previous = $0.waiting
      $0.waiting = [:]
      return previous
    }
    for finish in pending.values { finish(.reconsider) }
  }

  private func take(_ token: Ticket) -> Pending? {
    state.withLock { $0.waiting.removeValue(forKey: ObjectIdentifier(token)) }
  }

  func submit<T: Sendable>(
    on queue: DispatchQueue, during expected: UploadReads?,
    _ body: @escaping @Sendable () throws -> T
  ) async throws -> Outcome<T> {
    let token = Ticket()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let finish: Pending = { turn in
          switch turn {
          case .start:
            continuation.resume(with: Result { .value(try body()) })
          case .reconsider:
            continuation.resume(returning: .reconsider)
          case .cancel:
            continuation.resume(throwing: CancellationError())
          }
        }
        let immediate: Turn? = state.withLock {
          if Task.isCancelled { return .cancel }
          guard $0.upload === expected else { return .reconsider }
          $0.waiting[ObjectIdentifier(token)] = finish
          return nil
        }
        if let immediate {
          finish(immediate)
        } else {
          // The dispatch block retains only this small ticket and the gate.
          // A canceled request releases its captures even on a stalled queue.
          queue.async { [self] in take(token)?(.start) }
          #if DEBUG
            Storage.readEnqueued?()
          #endif
        }
      }
    } onCancel: {
      self.take(token)?(.cancel)
    }
  }
}
