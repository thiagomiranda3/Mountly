import Foundation

/// Track the caller's position, not the end of a speculative fetch. Two small
/// adjacent reads are common during a preview and often precede a long seek.
struct ReadAhead {
  private var path = "", version = ""
  private var end: Int64 = -1, size: Int64 = -1
  private var consecutive = 0
  private var largeReads = 0
  private var served: ContinuousClock.Instant?

  /// Measure time *after* delivery. A slow server must not be mistaken for
  /// an intermittent reader and penalized with smaller sequential windows.
  mutating func delivered(at now: ContinuousClock.Instant = .now) { served = now }

  mutating func observe(
    path: String, entry: Entry, at: Int64, count: Int, ceiling: Int, adaptive: Bool = false,
    now: ContinuousClock.Instant = .now
  ) -> Int {
    let follows =
      end == at && entry.size == size && self.path.utf8.elementsEqual(path.utf8)
      && version.utf8.elementsEqual(entry.etag.utf8)
    let paused = adaptive && served.map { now - $0 >= .milliseconds(120) } == true
    let streaming = follows && !paused
    consecutive = streaming ? min(6, consecutive + 1) : 1
    largeReads = count >= 512 << 10 ? (streaming ? min(6, largeReads + 1) : 1) : 0
    self.path = path
    version = entry.etag
    size = entry.size
    end = at + Int64(count)
    guard consecutive >= 3 else { return count }
    // Preview and random reads keep the conservative ceiling. Grow only
    // after sustained large sequential requests, never past the object.
    let limit = adaptive && largeReads < 6 ? min(512 << 10, ceiling) : ceiling
    let target = (128 << 10) << (2 * (consecutive - 3))
    return min(Int(size - at), max(count, min(limit, target)))
  }
}
