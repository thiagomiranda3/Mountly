import Foundation
import Testing

@testable import MountCore

@MainActor private final class Dashboard {
  var samples = [(Int64, Int64)]()
  func draw(_ done: Int64, _ total: Int64) { samples.append((done, total)) }
}

@Test @MainActor func copyProgressCoalescesAndClosesOnTheMainActor() async throws {
  let dashboard = Dashboard()
  let updates = CopyUpdates(dashboard.draw)
  for i: Int64 in 0...100_000 { updates.report(i, 200_000) }
  #expect(dashboard.samples.isEmpty)
  // No sleeps: execute after all previously enqueued main-queue work.
  await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
  #expect(dashboard.samples.count == 1)
  #expect(dashboard.samples.last?.0 == 100_000 && dashboard.samples.last?.1 == 200_000)
  updates.report(150_000, 200_000)
  updates.report(200_000, 200_000)
  updates.finish()
  updates.report(0, 1)
  updates.finish()
  await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
  #expect(dashboard.samples.count == 2)
  #expect(dashboard.samples.last?.0 == 200_000)
}

@Test @MainActor func concurrentCopyCountersNeverCrossDestinations() async throws {
  let a = Dashboard()
  let b = Dashboard()
  let first = CopyUpdates(a.draw)
  let second = CopyUpdates(b.draw)
  await withTaskGroup(of: Void.self) { group in
    for i in 1...8 {
      group.addTask {
        let updates = i.isMultiple(of: 2) ? second : first
        for n: Int64 in 0..<5000 { updates.report(n, i.isMultiple(of: 2) ? 8000 : 6000) }
      }
    }
  }
  first.report(6000, 6000)
  second.report(8000, 8000)
  first.finish()
  second.finish()
  #expect(a.samples.last?.0 == 6000 && a.samples.allSatisfy { $0.1 == 6000 })
  #expect(b.samples.last?.0 == 8000 && b.samples.allSatisfy { $0.1 == 8000 })
}

@Test @MainActor func closedCopyCounterRejectsConcurrentLateMessages() async throws {
  let dashboard = Dashboard()
  let updates = CopyUpdates(dashboard.draw)
  updates.report(17, 33)
  updates.finish()
  await withTaskGroup(of: Void.self) { group in
    for i: Int64 in 1...10 {
      group.addTask { updates.report(i, 20) }
    }
  }
  #expect(dashboard.samples.count == 1)
  #expect(dashboard.samples.last?.0 == 17)
}

@Test @MainActor func copyVerificationAndBytesCoalesceIndependently() async {
  let control = DownloadControl()
  let dashboard = Dashboard()
  var phases = [CopyPhase]()
  let updates = CopyUpdates(control: control, phase: { phases.append($0) }, dashboard.draw)
  updates.report(500, 2048)
  for i in 0..<500 {
    control.setPhase(.checkingPrefix(checked: Int64(i), saved: 500))
  }
  await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
  #expect(phases == [.checkingPrefix(checked: 499, saved: 500)])
  #expect(dashboard.samples.count == 1 && dashboard.samples.last?.0 == 500)
  control.setPhase(.transferring)
  updates.report(2048, 2048)
  updates.finish()
  control.setPhase(.waitingForReader)
  updates.report(17, 20)
  updates.finish()
  #expect(phases == [.checkingPrefix(checked: 499, saved: 500), .transferring])
  #expect(dashboard.samples.count == 2 && dashboard.samples.last?.0 == 2048)
}
