import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private enum DraftFailure: Error {
    case waitingForDisplay, diskFull
  }

  @Test @MainActor func draftPresentationRemainsAvailableDuringPersistence() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = try DraftQueue(root)
    let name = "document.txt"
    try queue.register([name])
    let previous = queue.review
    let first = try #require(previous.paths[name])
    let (started, notify) = AsyncStream<Void>.makeStream()
    let resume = DispatchSemaphore(value: 0)
    let writer = Task.detached {
      defer { notify.finish() }
      try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
        try DraftQueue.$beforePersist.withValue({
          notify.yield()
          guard resume.wait(timeout: .now() + .seconds(2)) == .success else {
            throw DraftFailure.waitingForDisplay
          }
        }) {
          try queue.register([name])
        }
      }
    }
    var pending = started.makeAsyncIterator()
    let reached: Void? = await pending.next()
    try #require(reached != nil)
    let start = ContinuousClock.now
    let visible = queue.review
    let couldEject = queue.isCurrent(visible)
    let elapsed = ContinuousClock.now - start
    resume.signal()
    print("Draft presentation while saving", elapsed)
    #expect(!couldEject)
    #expect(visible.paths == previous.paths)
    try await writer.value
    let updated = queue.review
    #expect(!queue.isCurrent(visible))
    #expect(queue.isCurrent(updated))
    #expect(updated.paths[name] != first)
    #expect(updated.paths == queue.paths)
    try queue.clearReviewed(previous)
    try queue.confirmed(name, event: first)
    #expect(queue.paths == updated.paths)
    #expect(try DraftQueue(root).review.paths == updated.paths)
  }

  @Test @MainActor func draftPresentationKeepsFailuresAndRejectsStaleAcknowledgement() async throws
  {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = try DraftQueue(root)
    let name = "document.txt"
    try queue.register([name])
    let before = queue.review
    let event = try #require(before.paths[name])
    #expect(!before.needsReview && !before.massChanges)
    DraftQueue.$beforePersist.withValue({ throw DraftFailure.diskFull }) {
      #expect(throws: DraftFailure.self) { try queue.register([name]) }
    }
    let gap = queue.review
    #expect(gap.needsReview && !gap.massChanges)
    #expect(gap.paths == before.paths)
    #expect(try await !queue.markReviewed(before))
    try await queue.confirmUnchanged(name, event: event)
    #expect(queue.review.paths == before.paths)
    #expect(queue.needsReview)
    await DraftQueue.$beforePersist.withValue({
      #expect(!Thread.isMainThread)
      throw DraftFailure.diskFull
    }) {
      await #expect(throws: DraftFailure.self) { try await queue.markReviewed(gap) }
    }
    #expect(queue.review.needsReview)
    #expect(try DraftQueue(root).paths == before.paths)
    try queue.registerEvents(.init(touched: Set((0..<32).map(String.init))))
    let burst = queue.review
    #expect(burst.massChanges && burst.needsReview)
    let disk = try DraftQueue(root).review
    #expect(disk.massChanges && disk.needsReview)
    #expect(burst.paths == disk.paths)
    #expect(try await !queue.markReviewed(disk))
    #expect(try await !queue.markReviewed(gap))
    let acknowledged = try await DraftQueue.$beforePersist.withValue({
      #expect(!Thread.isMainThread)
    }) {
      try await queue.markReviewed(burst)
    }
    #expect(acknowledged)
    #expect(queue.review.paths.isEmpty && !queue.review.needsReview && !queue.review.massChanges)
    #expect(try DraftQueue(root).review.paths.isEmpty)
  }

  @Test @MainActor func draftPresentationConfirmationHonorsCancellationAndToken() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = try DraftQueue(root)
    let name = "document.txt"
    try queue.register([name])
    let old = queue.review
    try queue.register([name])
    let latest = queue.review
    let first = try #require(old.paths[name])
    let event = try #require(latest.paths[name])
    try await queue.confirmUnchanged(name, event: first)
    #expect(queue.review.paths == latest.paths)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      await #expect(throws: CancellationError.self) { try await queue.markReviewed(latest) }
      await #expect(throws: CancellationError.self) {
        try await queue.confirmUnchanged(name, event: event)
      }
    }
    await cancelled.value
    #expect(queue.review.paths == latest.paths)
    #expect(try DraftQueue(root).paths == latest.paths)
    try await DraftQueue.$beforePersist.withValue({ #expect(!Thread.isMainThread) }) {
      try await queue.confirmUnchanged(name, event: event)
    }
    #expect(queue.review.paths.isEmpty)
    #expect(try DraftQueue(root).paths.isEmpty)
    #expect(try await !queue.markReviewed(latest))
  }
#endif
