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
  // A reset can leave the upload unchanged (often nil). Comparing just
  // the upload would miss a transition between planning and admission.
  struct Position: Sendable {
    fileprivate(set) var upload: UploadReads?
    fileprivate var revision: UInt64 = 0
  }
  private struct State {
    var position = Position()
    var running = 0
    var waiting: [ObjectIdentifier: Pending] = [:]
    // Authoritative reads stay in order on the volume queue across
    // upload transitions. Cancellation and session loss still retire them.
    var ordered: [ObjectIdentifier: Pending] = [:]
  }
  private let state = Mutex(State())

  var position: Position { state.withLock { $0.position } }

  func set(_ upload: UploadReads?) {
    wake { $0.position.upload = upload }
  }

  func sessionChanged() {
    wake(reset: true) { _ in }
  }

  private func wake(reset: Bool = false, _ change: (inout State) -> Void) {
    let (pending, ordered) = state.withLock {
      change(&$0)
      $0.position.revision &+= 1
      let previous = $0.waiting
      $0.waiting = [:]
      let ordered = reset ? $0.ordered : [:]
      if reset { $0.ordered = [:] }
      return (previous, ordered)
    }
    for finish in pending.values { finish(.reconsider) }
    for finish in ordered.values { finish(.reconsider) }
  }

  /// Reserve and enqueue a direct turn under the same lock as publication.
  /// Otherwise a writer could overtake a reader between the idle check and
  /// dispatch. Only a busy queue needs a cancellation ticket.
  func execute<T: Sendable>(
    on queue: DispatchQueue, ifBusy fallback: T? = nil,
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    return try await withCheckedThrowingContinuation { continuation in
      let queued = state.withLock { value in
        if fallback != nil
          && (value.running != 0 || value.position.upload != nil || !value.waiting.isEmpty
            || !value.ordered.isEmpty)
        {
          return false
        }
        value.running += 1
        queue.async { [self] in
          let result = Result { try work() }
          completed()
          continuation.resume(with: result)
        }
        return true
      }
      if !queued, let fallback { continuation.resume(returning: fallback) }
    }
  }

  private func completed() {
    state.withLock { $0.running -= 1 }
  }

  private func take(_ token: Ticket, starting: Bool = false) -> Pending? {
    state.withLock {
      let id = ObjectIdentifier(token)
      let request = $0.waiting.removeValue(forKey: id) ?? $0.ordered.removeValue(forKey: id)
      if starting && request != nil { $0.running += 1 }
      return request
    }
  }

  func submit<T: Sendable>(
    on queue: DispatchQueue, during expected: Position, redirectable: Bool = true,
    _ body: @escaping @Sendable () throws -> T
  ) async throws -> Outcome<T> {
    let token = Ticket()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let finish: Pending = { turn in
          switch turn {
          case .start:
            let result: Result<Outcome<T>, Error> = Result { .value(try body()) }
            self.completed()
            continuation.resume(with: result)
          case .reconsider:
            continuation.resume(returning: .reconsider)
          case .cancel:
            continuation.resume(throwing: CancellationError())
          }
        }
        let immediate: Turn? = state.withLock {
          if Task.isCancelled { return .cancel }
          guard $0.position.revision == expected.revision else { return .reconsider }
          if redirectable {
            $0.waiting[ObjectIdentifier(token)] = finish
          } else {
            $0.ordered[ObjectIdentifier(token)] = finish
          }
          // Publish the queue position under the same lock as the
          // ticket. Canceled blocks retain only the gate and their ID.
          queue.async { [self] in take(token, starting: true)?(.start) }
          return nil
        }
        if let immediate {
          finish(immediate)
        } else {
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
