import Foundation
import Synchronization

/// One start per bridge. The stream and its deadline exist only while
/// Network.framework is choosing a loopback port, never while serving I/O.
final class ListenerStartup: Sendable {
  typealias Signal = AsyncThrowingStream<UInt16, Error>.Continuation
  private enum Phase: Sendable {
    case idle
    case starting(Signal)
    case running
    case stopped
  }

  private let phase = Mutex<Phase>(.idle)

  func port(
    timeout: Duration = .seconds(10), start: (Signal) -> Void, cancel: () -> Void
  ) async throws -> UInt16 {
    try Task.checkCancellation()
    let (events, signal) = AsyncThrowingStream<UInt16, Error>.makeStream(
      bufferingPolicy: .bufferingOldest(1))
    try phase.withLock { current in
      switch current {
      case .idle: break
      case .stopped: throw CancellationError()
      case .starting, .running: throw Failure(L("A sessão local já foi iniciada."))
      }
      current = .starting(signal)
      // Only configure and start the listener here. Its callbacks run on
      // another queue. stop() cannot cancel between setup and start.
      start(signal)
    }
    let deadline = Task.detached(priority: .utility) {
      do { try await Task.sleep(for: timeout) } catch { return }
      signal.finish(throwing: Failure(L("O serviço local demorou para iniciar. Tente novamente.")))
    }
    defer {
      deadline.cancel()
      signal.finish()
    }
    do {
      var iterator = events.makeAsyncIterator()
      guard let value = try await iterator.next() else { throw CancellationError() }
      try Task.checkCancellation()
      guard value != 0 else { throw Failure(L("Falha ao preparar a sessão local.")) }
      try phase.withLock { current in
        guard case .starting = current else { throw CancellationError() }
        current = .running
      }
      return value
    } catch {
      stop()
      cancel()
      throw error
    }
  }

  func stop() {
    let signal: Signal? = phase.withLock { current in
      defer { current = .stopped }
      if case .starting(let signal) = current { return signal }
      return nil
    }
    signal?.finish(throwing: CancellationError())
  }
}
