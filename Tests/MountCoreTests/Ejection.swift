import Foundation
import Testing

@testable import MountCore

@Test func mountTableDistinguishesAPathFromAnAttachedVolume() async throws {
  let root = URL(filePath: "/", directoryHint: .isDirectory)
  let missing = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
  let other = URL(string: "https://example.invalid/")!
  let long = root.appendingPathComponent(String(repeating: "a", count: 4096), isDirectory: true)
  #expect(try await Mount.isMounted(root))
  #expect(try await !Mount.isMounted(missing))
  #expect(throws: POSIXError.self) { try MountTable.contains(other) }
  #expect(throws: POSIXError.self) { try MountTable.contains(long) }
  let cancelled = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try await Mount.isMounted(root)
  }
  await #expect(throws: CancellationError.self) { try await cancelled.value }
}

#if DEBUG
  @Test @MainActor func ejectionCheckRefusesADraftDuringEventDelivery() async throws {
    guard ProcessInfo.processInfo.environment["MOUNTLY_EJECTION_EVENTS"] == "1" else { return }
    let fm = FileManager.default
    // macOS may suppress events under the private system temporary directory.
    let root = URL(filePath: fm.currentDirectoryPath)
      .appendingPathComponent(".build").appendingPathComponent(UUID().uuidString)
    let point = root.appendingPathComponent("Volume")
    try fm.createDirectory(at: point, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let drafts = try DraftQueue(root)
    let earlier = drafts.review
    let (started, notify) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let name = "File.txt"
    let events = try DiskEvents(point) { batch in
      do {
        if batch?.writes.contains(name) == true {
          _ = try DraftQueue.$beforePersist.withValue({
            notify.yield()
            guard release.wait(timeout: .now() + 4) == .success else {
              throw Failure("Event writer was not released")
            }
          }) {
            try drafts.registerEvents(batch)
          }
        } else {
          try drafts.registerEvents(batch)
        }
      } catch { Issue.record(error) }
    }
    let timeout = Task {
      try await Task.sleep(for: .seconds(6))
      notify.finish()
    }
    defer { timeout.cancel() }
    try Data("edit".utf8).write(to: point.appendingPathComponent(name))
    var iterator = started.makeAsyncIterator()
    let reached: Void? = await iterator.next()
    let empty = drafts.review.paths.isEmpty
    let permitted = drafts.isCurrent(earlier)
    release.signal()
    try #require(reached != nil)
    #expect(empty && !permitted)
    try await events.flushForEjection(since: .now)
    #expect(!drafts.isCurrent(earlier))
    #expect(drafts.isCurrent(drafts.review))
    #expect(drafts.review.paths[name] != nil)
    #expect(try DraftQueue(root).paths == drafts.review.paths)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await events.flushForEjection(since: .now)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
  }
#endif
