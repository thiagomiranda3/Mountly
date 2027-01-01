import Foundation
import Synchronization

/// One cache per volume. Only the volume queue fills it, after receiving
/// and validating the entire directory. Readers take immutable snapshots.
/// Never hold this lock over a network call, index build, filter or hash.
final class DirectoryCache: Sendable {
  struct Listing: Sendable {
    // Dictionary keys compare Unicode equivalents. Keep the exact server
    // spelling from the same response as the entries, even across eviction.
    let directory: String
    let date: ContinuousClock.Instant
    let entries: [Entry]
    let index: [String: Int]
    var verifier: UInt64?
    let finderIndex: FinderDirectory.IndexCache?
  }
  // A few depth-zero metadata requests may arrive after the initial
  // listing. Preserve only negative answers, with their original date.
  private static let nativeProbes: [String: UInt8] = [
    ".VolumeIcon.icns": 1, ".DS_Store": 2, ".Spotlight-V100": 4,
    ".metadata_never_index_unless_rootfs": 8, ".metadata_never_index": 16,
    ".metadata_direct_scope_only": 32,
  ]

  private struct State {
    var listings = [String: Listing]()
    var hits = 0
    var clearing = 0
    // The native client frequently probes the root's AppleDouble metadata,
    // even on a closed window. Remember absence only from a complete listing.
    var rootSidecarAbsent = false
    var absent: (since: ContinuousClock.Instant, mask: UInt8)?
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

  func rootProbeAbsent(
    _ name: String, ttl: Duration, now: ContinuousClock.Instant = .now
  ) -> Bool {
    if name == "._." { return rootSidecarAbsent }
    guard name.utf8.first == 46, let bit = Self.nativeProbes[name] else { return false }
    return state.withLock {
      guard $0.clearing == 0, let absent = $0.absent, absent.since.duration(to: now) < ttl
      else { return false }
      return absent.mask & bit != 0
    }
  }

  func removeAll(
    scheduled: Bool = false, idle: Bool = false, preserveRootProbes: Bool = false
  ) {
    let previous = state.withLock {
      let old = $0.listings
      $0.listings = [:]
      if !idle && !preserveRootProbes {
        $0.rootSidecarAbsent = false
        $0.absent = nil
      }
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

  /// A concurrent refresh or the staging overlay can supply a different
  /// list of exactly the same size. Compare the two *live* array buffers,
  /// not a path, a timestamp, or a pointer saved outside its lifetime.
  func largeListing(for path: String, matching items: [Entry]) -> Listing? {
    guard items.count > FolderPages.limit, let listing = self[path],
      listing.entries.count == items.count
    else { return nil }
    return items.withUnsafeBufferPointer { a in
      listing.entries.withUnsafeBufferPointer { b in
        a.baseAddress == b.baseAddress ? listing : nil
      }
    }
  }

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
    let listing = Listing(
      directory: path, date: .now, entries: entries, index: index,
      finderIndex: entries.count > FolderPages.limit ? FinderDirectory.IndexCache() : nil)
    var absent: UInt8 = 0
    if path.isEmpty {
      for (name, bit) in Self.nativeProbes where index[name] == nil { absent |= bit }
    }
    state.withLock {
      $0.listings[path] = listing
      if path.isEmpty {
        $0.rootSidecarAbsent = index["._."] == nil
        $0.absent = (listing.date, absent)
      }
    }
    return index
  }
}
