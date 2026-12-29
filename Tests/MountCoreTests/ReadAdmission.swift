import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  @Test func queuedLookupLeavesNoWorkBehind() async throws {
    let gate = ReadAdmission()
    // Keep the volume queue inactive until all tickets are withdrawn.
    // The cooperative pool also runs mock servers and protocol tests.
    // Give completion its own executor and time only the withdrawal,
    // not the delay until the test driver gets a turn to request it.
    let coordinator = DispatchQueue(label: "Test.admission.completion", qos: .userInitiated)
    let queue = DispatchQueue(label: "Test.stalled", attributes: .initiallyInactive)
    let watchdog = DispatchSource.makeTimerSource()
    watchdog.setEventHandler {
      Issue.record("A ticket did not complete while the queue was inactive")
      queue.activate()
    }
    watchdog.activate()
    defer {
      watchdog.cancel()
      queue.activate()
    }
    let calls = Mutex(0)
    for i in 0..<64 {
      let (started, signal) = AsyncStream<Void>.makeStream()
      let task = Task(executorPreference: coordinator) {
        defer {
          watchdog.schedule(deadline: .distantFuture)
          signal.finish()
        }
        watchdog.schedule(deadline: .now() + 5)
        return try await Storage.$readEnqueued.withValue({
          watchdog.schedule(deadline: .distantFuture)
          signal.yield()
        }) {
          try await gate.submit(on: queue, during: gate.position) {
            calls.withLock { $0 += 1 }
          }
        }
      }
      var received = started.makeAsyncIterator()
      let enqueued: Void? = await received.next()
      try #require(enqueued != nil)
      watchdog.schedule(deadline: .now() + 5)
      if i.isMultiple(of: 2) {
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
      } else {
        gate.sessionChanged()
        guard case .reconsider = try await task.value else {
          Issue.record("Request ran after reset")
          continue
        }
      }
    }
    watchdog.cancel()
    queue.activate()
    let final = try await gate.submit(on: queue, during: gate.position) { calls.withLock { $0 } }
    guard case .value(let count) = final else {
      Issue.record("Queue did not drain")
      return
    }
    #expect(count == 0)
  }
#endif

@Test func sessionChangeBetweenPlanningAndEnqueue() async throws {
  let gate = ReadAdmission()
  let queue = DispatchQueue(label: "Test.staleAdmission")
  let planned = gate.position
  gate.sessionChanged()
  let late = try await gate.submit(on: queue, during: planned) { 1 }
  guard case .reconsider = late else {
    Issue.record("The old request missed the reset and entered the stalled queue")
    return
  }
  let next = try await gate.submit(on: queue, during: gate.position) { 2 }
  guard case .value(2) = next else {
    Issue.record("New observation could not use the volume")
    return
  }
}

@Test func queuedLookupRacesHaveOneOwner() async throws {
  let gate = ReadAdmission()
  let upload = UploadReads("target", session: 1, directory: "", entries: [], claim: nil)
  let queue = DispatchQueue(label: "Test.admission")
  let ran = Mutex(Set<Int>())
  try await withThrowingTaskGroup(of: Void.self) { group in
    for i in 0..<1024 {
      group.addTask {
        let task = Task {
          try await gate.submit(on: queue, during: gate.position) {
            ran.withLock { $0.insert(i).inserted }
          }
        }
        if i.isMultiple(of: 3) { task.cancel() }
        if i.isMultiple(of: 5) { gate.set(i.isMultiple(of: 2) ? upload : nil) }
        do {
          switch try await task.value {
          case .reconsider: #expect(!ran.withLock { $0.contains(i) })
          case .value(let first): #expect(first && ran.withLock { $0.contains(i) })
          }
        } catch is CancellationError {
          #expect(!ran.withLock { $0.contains(i) })
        }
      }
      if i >= 32 { _ = try await group.next() }
    }
    try await group.waitForAll()
  }
  let status = try await gate.submit(on: queue, during: gate.position) { 42 }
  guard case .value(42) = status else {
    Issue.record("The next reader failed")
    return
  }
}
