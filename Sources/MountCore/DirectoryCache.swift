import Foundation
import Synchronization

/// One cache per volume. Only the volume queue fills it, after receiving
/// and validating the entire directory. Readers take immutable snapshots.
/// Never hold this lock over a network call, index build, filter or hash.
final class DirectoryCache: Sendable {
  struct Listing: Sendable {
    let date: ContinuousClock.Instant
    let entries: [Entry]
    let index: [String: Int]
    var verifier: UInt64?
  }
  private struct State {
    var listings = [String: Listing]()
    var hits = 0
    var clearing = 0
    // The native client frequently probes the root's AppleDouble metadata,
    // even on a closed window. Remember absence only from a complete listing.
    var rootSidecarAbsent = false
  }
  private let state = Mutex(State())

  var totals: (hits: Int, entries: Int) {
    state.withLock { ($0.hits, $0.listings.values.reduce(0) { $0 + $1.entries.count }) }
  }

  // Called before enqueueing the clear. A slow response can still populate
  // the cache in between. Do not expose it to a concurrent observer, even
  // if two refresh requests overlap.
  func willClear() { state.withLock { $0.clearing += 1 } }

  var rootSidecarAbsent: Bool {
    state.withLock { $0.clearing == 0 && $0.rootSidecarAbsent }
  }

  func removeAll(scheduled: Bool = false, idle: Bool = false) {
    let previous = state.withLock {
      let old = $0.listings
      $0.listings = [:]
      if !idle { $0.rootSidecarAbsent = false }
      if scheduled { $0.clearing -= 1 }
      return old
    }
    withExtendedLifetime(previous) {}
  }

  func recent(
    _ path: String, ttl: Duration, concurrent: Bool = false,
    now: ContinuousClock.Instant = .now
  ) -> Listing? {
    state.withLock {
      guard !concurrent || $0.clearing == 0, let item = $0.listings[path],
        item.date.duration(to: now) < ttl
      else { return nil }
      $0.hits += 1
      return item
    }
  }

  /// Access to a listing already checked in this turn. These methods are
  /// reserved for the writer and the directory verifier on the volume queue.
  subscript(_ path: String) -> Listing? { state.withLock { $0.listings[path] } }

  func setVerifier(_ value: UInt64, for path: String) {
    state.withLock { $0.listings[path]?.verifier = value }
  }

  func insert(_ entries: [Entry], for path: String) -> [String: Int] {
    let retired = state.withLock { value in
      // Preserve the existing limits: one large directory, up to 25,000
      // other entries, at most 64 folders altogether.
      var removed = [Listing]()
      if let old = value.listings.removeValue(forKey: path) { removed.append(old) }
      let limit = 25_000
      let large = entries.count > limit
      var small = large ? 0 : entries.count
      for item in value.listings.values where item.entries.count <= limit {
        small += item.entries.count
      }
      if large || small > limit || value.listings.count >= 64 {
        for (key, old) in value.listings.sorted(by: { $0.value.date < $1.value.date }) {
          let big = old.entries.count > limit
          if big && large || small > limit || value.listings.count >= 64 {
            if !big { small -= old.entries.count }
            removed.append(old)
            value.listings[key] = nil
          }
        }
      }
      return removed
    }
    // Release large arrays after unlocking.
    withExtendedLifetime(retired) {}
    // Build the name index before publication. A partial listing must not
    // hide an existing name or report an item from another index.
    var index = [String: Int](minimumCapacity: entries.count)
    for (offset, item) in entries.enumerated() { index[item.name] = offset }
    let listing = Listing(date: .now, entries: entries, index: index)
    state.withLock {
      $0.listings[path] = listing
      if path.isEmpty { $0.rootSidecarAbsent = index["._."] == nil }
    }
    return index
  }
}
