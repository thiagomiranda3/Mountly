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
            // Block exactly one persistence attempt. The serial FSEvents
            // queue can deliver the create and modify in separate batches.
            guard case .enqueued = notify.yield() else { return }
            notify.finish()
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
    let first = try #require(drafts.review.paths[name])
    // A later save must invalidate the first nomination, even if the
    // system delivered several events for the initial create.
    try Data("edit again".utf8).write(to: point.appendingPathComponent(name))
    try await events.flushForEjection(since: .now)
    let second = try #require(drafts.review.paths[name])
    #expect(second != first)
    #expect(!drafts.review.needsReview)
    #expect(try DraftQueue(root).paths == drafts.review.paths)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await events.flushForEjection(since: .now)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
  }
#endif

@Test func mountIdentityUsesOnlyLocalURLComponents() throws {
  let canonical = URL(filePath: "/var/tmp/Dados #1 + %", directoryHint: .isDirectory)
  let aliases = [
    "file:///private/var/tmp/Dados%20%231%20+%20%25/",
    "file:///System/Volumes/Data/private/var/tmp/Dados%20%231%20+%20%25",
    "file://localhost/var/tmp/Dados%20%231%20%2B%20%25/",
  ]
  for spelling in aliases {
    let other = try #require(URL(string: spelling))
    #expect(Mount.samePoint(canonical, other))
    #expect(MountTable.localPath(other) == canonical.path)
  }
  let composed = URL(filePath: "/Volumes/Relatório", directoryHint: .isDirectory)
  let decomposed = URL(filePath: "/Volumes/Relato\u{301}rio", directoryHint: .isDirectory)
  #expect(Mount.samePoint(composed, decomposed))
  #expect(
    !Mount.samePoint(composed, URL(filePath: "/Volumes/relatório", directoryHint: .isDirectory)))
  let percent = URL(filePath: "/Volumes/%2F", directoryHint: .isDirectory)
  #expect(MountTable.localPath(percent) == "/Volumes/%2F")
  #expect(
    !Mount.samePoint(canonical, canonical.appending(path: "Child", directoryHint: .isDirectory)))
}

@Test func ambiguousURLCannotAuthorizeEjection() throws {
  for value in [
    "file://other.invalid/Volumes/A", "file://foo@localhost/Volumes/A",
    "file://localhost:999/Volumes/A", "https://localhost/Volumes/A",
    "file:///Volumes/one/%2e%2e/A", "file:///Volumes/./A", "file:///Volumes//A",
    "file:///Volumes/A?query", "file:///Volumes/A#fragment",
    "file:///Volumes/%2F", "file:///Volumes/A%00B", "file:///Volumes/%FF",
  ] {
    let url = try #require(URL(string: value))
    #expect(!Mount.samePoint(url, url), "Unexpected mount URL \(value)")
    #expect(throws: POSIXError.self) { try MountTable.contains(url) }
  }
}
