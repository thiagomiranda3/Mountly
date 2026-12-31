import Foundation
import Synchronization
import Testing

@testable import MountCore

private enum StartupInterruption: CaseIterable, Sendable {
  case cancelled, stopped, failed, silent, missingPort, ready
}

@Test(arguments: StartupInterruption.allCases)
private func listenerStartupSettlesOnce(_ interruption: StartupInterruption) async throws {
  // Model Network.framework's callbacks on their own queue. A busy
  // cooperative pool must not delay the test driver past a real timeout.
  let driver = DispatchQueue(label: "Test.listener.callbacks", qos: .userInitiated)
  try await withTaskExecutorPreference(driver) {
    try await exerciseStartup(interruption)
  }
}

private func exerciseStartup(_ interruption: StartupInterruption) async throws {
  let startup = ListenerStartup()
  let cancellations = Mutex(0)
  let (started, send) = AsyncStream<ListenerStartup.Signal>.makeStream()
  let operation = Task {
    defer { send.finish() }
    return try await startup.port(
      timeout: interruption == .silent ? .milliseconds(30) : .seconds(5),
      start: { signal in send.yield(signal) },
      cancel: { cancellations.withLock { $0 += 1 } })
  }
  var events = started.makeAsyncIterator()
  let pending = await events.next()
  let signal = try #require(pending)
  if interruption != .silent {
    let duplicate = await #expect(throws: Failure.self) {
      try await startup.port(
        start: { _ in Issue.record("Started a second listener") },
        cancel: { Issue.record("Cancelled the original listener") })
    }
    #expect(duplicate?.message == L("A sessão local já foi iniciada."))
  }

  switch interruption {
  case .cancelled:
    operation.cancel()
    await #expect(throws: CancellationError.self) { try await operation.value }
  case .stopped:
    startup.stop()
    await #expect(throws: CancellationError.self) { try await operation.value }
  case .failed:
    signal.finish(throwing: POSIXError(.EADDRINUSE))
    await #expect(throws: POSIXError.self) { try await operation.value }
  case .silent:
    let error = await #expect(throws: Failure.self) { try await operation.value }
    #expect(error?.message == L("O serviço local demorou para iniciar. Tente novamente."))
  case .missingPort:
    signal.yield(0)
    let error = await #expect(throws: Failure.self) { try await operation.value }
    #expect(error?.message == L("Falha ao preparar a sessão local."))
  case .ready:
    signal.yield(64512)
    signal.finish()
    #expect(try await operation.value == 64512)
  }

  if case .terminated = signal.yield(64513) {
  } else {
    Issue.record("Accepted a late readiness event")
  }
  startup.stop()
  startup.stop()
  #expect(cancellations.withLock { $0 } == (interruption == .ready ? 0 : 1))
  await #expect(throws: CancellationError.self) {
    try await startup.port(
      start: { _ in Issue.record("Started a stopped listener") },
      cancel: { Issue.record("Cancelled twice") })
  }
}

@Test func listenerStartupPrecancelAndSimultaneousCompletion() async throws {
  let before = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try await ListenerStartup().port(
      start: { _ in Issue.record("Started after cancellation") }, cancel: {})
  }
  await #expect(throws: CancellationError.self) { try await before.value }

  for _ in 0..<100 {
    let startup = ListenerStartup()
    let (started, send) = AsyncStream<ListenerStartup.Signal>.makeStream()
    let worker = Task {
      defer { send.finish() }
      return try await startup.port(
        start: { signal in send.yield(signal) }, cancel: {})
    }
    var events = started.makeAsyncIterator()
    let next = await events.next()
    let signal = try #require(next)
    await withTaskGroup(of: Void.self) { group in
      group.addTask { startup.stop() }
      group.addTask { worker.cancel() }
      group.addTask { signal.yield(64512) }
    }
    do {
      #expect(try await worker.value == 64512)
    } catch is CancellationError {}
  }
}
