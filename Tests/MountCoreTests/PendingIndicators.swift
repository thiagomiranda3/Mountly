import BadgeKit
import Foundation
import Testing

@Test @MainActor func finderPendingReconnectionClearsMarksAndIgnoresTheOldReply() throws {
  let key = Data("Fotos".utf8)
  let pending = PendingIndicators()
  pending.enter(key, path: "Docs")
  pending.request(key, path: "Docs/a")
  #expect(pending.expiring == 0)
  var first = try #require(pending.take(key))
  let oldView = first.snapshot()
  let old = try #require(oldView.response([.pending]))
  #expect(first.update(old).count == 1)
  #expect(first.mark("Docs/a") == .pending)
  pending.disconnected(key, window: first)
  #expect(pending.count == 1)
  #expect(pending.expiring == 0)
  var second = try #require(pending.take(key))
  #expect(second.mark("Docs/a") == FinderMark.none)
  #expect(second.update(old).isEmpty)
  let current = second.snapshot()
  #expect(current.id != oldView.id)
  #expect(second.update(old).isEmpty)
  let fresh = try #require(current.response([.conflict]))
  #expect(second.update(fresh).count == 1)
  #expect(second.update(old).isEmpty)
  #expect(second.mark("Docs/a") == .conflict)
  pending.disconnected(key, window: second)
  pending.leave(key, path: "Docs")
  #expect(pending.count == 0)
  #expect(pending.expiring == 0)
  pending.disconnected(key, window: IndicatorWindow())
  #expect(pending.count == 0)
}

@Test @MainActor func finderPendingKeepsDistinctRootsAndNestedFolders() throws {
  let a = Data("café".utf8)
  let b = Data("cafe\u{301}".utf8)
  let pending = PendingIndicators()
  pending.enter(a, path: "")
  pending.enter(a, path: "Sub")
  pending.request(a, path: "a")
  pending.request(a, path: "Sub/a")
  pending.enter(b, path: "")
  pending.request(b, path: "b")
  pending.leave(a, path: "")
  #expect(pending.count == 2)
  var first = try #require(pending.take(a))
  var second = try #require(pending.take(b))
  #expect(first.snapshot().paths == ["Sub/a"])
  #expect(second.snapshot().paths == ["b"])
  #expect(pending.count == 0)
}

@Test @MainActor func finderPendingPrioritizesOpenWindowsAndBoundsBytes() throws {
  let queue = PendingIndicators()
  let keys = (0..<6).map { Data([UInt8(65 + $0)]) }
  queue.enter(keys[0], path: "")
  queue.request(keys[1], path: "photo")
  for i in 2...4 { queue.enter(keys[i], path: "") }
  #expect(queue.count == 4)
  #expect(queue.take(keys[1]) == nil)
  #expect(queue.expiring == 0)
  queue.enter(keys[5], path: "../outside")
  #expect(queue.count == 4)
  queue.request(keys[5], path: "photo")
  #expect(queue.take(keys[5]) == nil)
  queue.request(keys[0], path: "recent")
  queue.enter(keys[5], path: "")
  #expect(queue.count == 4)
  #expect(queue.take(keys[2]) == nil)
  #expect(queue.take(keys[0])?.mark("recent") == FinderMark.none)
  let key = keys[5]
  for i in 0..<12_000 { queue.request(key, path: "Docs/\(i)") }
  var window = try #require(queue.take(key))
  #expect(window.count == 256)
  #expect(window.snapshot().paths.first == "Docs/11744")
  queue.disconnected(key, window: window)
  let suffix = String(repeating: "x", count: 3990)
  for i in 0..<64 {
    let name = "\(i)" + suffix
    queue.enter(key, path: name)
    queue.enter(key, path: name)
    queue.request(key, path: name + "/x")
  }
  let bounded = try #require(queue.take(key))
  #expect(bounded.count == 16)
  #expect(bounded.retainedPathBytes <= 128 << 10)
  #expect(bounded.retainedPathBytes > 120 << 10)
}

// Do not yield the actor. Reconnection can run before a scheduled
// expiry task even starts, for instance after the Mac wakes up.
@Test @MainActor func finderPendingExpiresBeforeMainActorCanRunItsTimer() throws {
  let queue = PendingIndicators(lifetime: .zero)
  let key = Data("Reconnected".utf8)
  queue.request(key, path: "stale")
  #expect(queue.take(key) == nil)
  queue.request(key, path: "old")
  queue.enter(key, path: "")
  queue.request(key, path: "new")
  var current = try #require(queue.take(key))
  #expect(current.snapshot().paths == ["new"])
  queue.enter(key, path: "")
  queue.request(key, path: "observed")
  var observed = try #require(queue.take(key))
  #expect(observed.snapshot().paths == ["observed"])
}

#if DEBUG
  @Test(.timeLimit(.minutes(1))) @MainActor func finderPendingExpiresOnlyUnobservedPaths()
    async throws
  {
    let queue = PendingIndicators(lifetime: .milliseconds(30))
    let idle = Data("Old".utf8)
    let open = Data("Open".utf8)
    let reused = Data("New".utf8)
    for key in [idle, open, reused] { queue.request(key, path: "a") }
    #expect(queue.expiring == 3)
    queue.enter(open, path: "")
    _ = queue.take(reused)
    queue.enter(reused, path: "")
    queue.request(reused, path: "b")
    #expect(queue.expiring == 1)
    await queue.waitForExpiry(idle)
    #expect(queue.expiring == 0)
    #expect(queue.count == 2)
    #expect(queue.take(idle) == nil)
    var window = try #require(queue.take(reused))
    #expect(window.snapshot().paths == ["b"])
    queue.leave(open, path: "")
    #expect(queue.count == 0)
  }
#endif
