import Foundation

/// Track the caller's position, not the end of a speculative fetch. Two small
/// adjacent reads are common during a preview and often precede a long seek.
struct ReadAhead {
  private var path = "", version = ""
  private var end: Int64 = -1, size: Int64 = -1
  private var consecutive = 0

  mutating func observe(path: String, entry: Entry, at: Int64, count: Int, ceiling: Int) -> Int {
    let follows =
      end == at && entry.size == size && self.path.utf8.elementsEqual(path.utf8)
      && version.utf8.elementsEqual(entry.etag.utf8)
    consecutive = follows ? min(6, consecutive + 1) : 1
    self.path = path
    version = entry.etag
    size = entry.size
    end = at + Int64(count)
    guard consecutive >= 3 else { return count }
    let target = (128 << 10) << (2 * (consecutive - 3))
    return min(Int(size - at), max(count, min(ceiling, target)))
  }
}
