import CryptoKit

/// Keep a bounded record of path fingerprints that may still need review.
/// A hit only denies a mutation. It can never prove a name, version or
/// right to replace a file. There are no file names, contents or timers.
///
/// The first eviction allocates 8 KiB. Older bits never get cleared when
/// the Bloom filter grows. Saturation asks for more reviews, never fewer.
struct FinderPathHistory {
  private struct Filter {
    var words: [UInt64]
    let mask: Int

    init(bits: Int) {
      words = Array(repeating: 0, count: bits / 64)
      mask = bits - 1
    }

    // Double hashing. An odd stride visits distinct bits in each of the
    // power-of-two tables. The fingerprint has already been hashed by
    // FinderVersions (normalized path digest) or FinderLocks (String).
    private static func test(_ key: UInt64, mask: Int, visit: (Int, UInt64) -> Bool) -> Bool {
      let start = Int(UInt32(truncatingIfNeeded: key))
      let step = Int(key >> 32) | 1
      for index in 0..<12 {
        let bit = (start + index * step) & mask
        if !visit(bit >> 6, UInt64(1) << (bit & 63)) { return false }
      }
      return true
    }

    mutating func add(_ key: UInt64) {
      _ = Self.test(key, mask: mask) { index, bit in
        words[index] |= bit
        return true
      }
    }

    func contains(_ key: UInt64) -> Bool {
      Self.test(key, mask: mask) { index, bit in words[index] & bit != 0 }
    }
  }

  private var layers = [Filter]()
  private var remaining = 0
  private static let sizes = [1 << 16, 1 << 20, 1 << 23]
  var bytes: Int { layers.reduce(0) { $0 + $1.words.count * MemoryLayout<UInt64>.stride } }

  mutating func add(_ digest: SHA256.Digest) {
    add(digest.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
  }

  func contains(_ digest: SHA256.Digest) -> Bool {
    contains(digest.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
  }

  mutating func add(_ key: UInt64) {
    if remaining == 0, layers.count < Self.sizes.count {
      let bits = Self.sizes[layers.count]
      layers.append(Filter(bits: bits))
      remaining = bits / 32
    }
    layers[layers.count - 1].add(key)
    if remaining > 0 { remaining -= 1 }
  }

  func contains(_ key: UInt64) -> Bool {
    layers.contains { $0.contains(key) }
  }
}

/// Overflow for native writes only. Every lock lasts at most ten minutes.
/// A window can collect entries for ten minutes and hold them for at most
/// another ten. This bounds both memory and the lifetime of a stale denial
/// even for a continuous stream of copies.
struct FinderLockHistory {
  typealias Instant = ContinuousClock.Instant
  private struct Window {
    let rotate: Instant
    var expires: Instant
    var history = FinderPathHistory()
  }

  private var previous: Window?
  private var current: Window?

  mutating func retain(_ keys: [Int: Instant], now: Instant) {
    if let old = current, old.rotate <= now {
      previous = old.expires > now ? old : nil
      current = nil
    }
    if (previous?.expires ?? now) <= now { previous = nil }
    for (key, expiry) in keys where expiry > now {
      if current == nil {
        current = Window(rotate: now + .seconds(600), expires: expiry)
      }
      current?.history.add(UInt64(truncatingIfNeeded: key))
      if (current?.expires ?? now) < expiry { current?.expires = expiry }
    }
  }

  mutating func contains(_ value: Int, at now: Instant) -> Bool {
    if (previous?.expires ?? now) <= now { previous = nil }
    if (current?.expires ?? now) <= now { current = nil }
    let key = UInt64(truncatingIfNeeded: value)
    return current?.history.contains(key) == true || previous?.history.contains(key) == true
  }
}
