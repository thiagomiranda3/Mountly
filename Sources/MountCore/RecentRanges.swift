import Foundation

/// The Finder and the network bridge can read the same object using different
/// chunk boundaries. Keep only offsets for the last object on the volume queue.
/// All bytes must still pass the ordinary keyed cache verification.
struct RecentRanges {
  private var path = ""
  private var version = ""
  private var size: Int64 = -1
  private var spans = [Range<Int64>]()

  mutating func select(_ name: String, entry: Entry) {
    guard
      size != entry.size || !path.utf8.elementsEqual(name.utf8)
        || !version.utf8.elementsEqual(entry.etag.utf8)
    else { return }
    spans.removeAll(keepingCapacity: true)
    path = name
    version = entry.etag
    size = entry.size
  }

  mutating func record(_ range: Range<Int64>) {
    guard range.count >= 4096 && range.count <= 4 << 20 else { return }
    spans.removeAll { $0 == range }
    if spans.count >= 64 { spans.removeFirst() }
    spans.append(range)
  }

  // Only trim the ends of the request. Never turn a single GET into several
  // smaller requests, even for a very fragmented file.
  mutating func read(
    at: Int64, count: Int, planned: Int, lookupBudget: Int = 4 << 20,
    lookup: (Range<Int64>) -> Data?,
    fetch: (Range<Int64>) throws -> Data
  ) throws -> (data: Data, reused: Bool) {
    var start = at
    var end = at + Int64(count)
    var prefix = Data()
    var suffix = [Data]()
    var budget = min(lookupBudget, max(2 << 20, count * 4))
    while start < end, budget > 0 {
      let leading = spans.filter { $0.contains(start) }.max { $0.upperBound < $1.upperBound }
      guard
        let range = leading
          ?? spans.filter({ $0.contains(end - 1) }).min(by: {
            $0.lowerBound < $1.lowerBound
          }), range.count <= budget
      else { break }
      budget -= range.count
      guard let bytes = lookup(range), bytes.count == range.count else {
        spans.removeAll { $0 == range }
        continue
      }
      let lower = max(start, range.lowerBound)
      let upper = min(end, range.upperBound)
      let offset = bytes.startIndex + Int(lower - range.lowerBound)
      let slice = bytes[offset..<(offset + Int(upper - lower))]
      if lower == start {
        prefix.append(slice)
        start = upper
      } else {
        suffix.append(Data(slice))
        end = lower
      }
    }
    let reused = start != at || end != at + Int64(count)
    if start < end {
      if !reused { end = at + Int64(planned) }
      let missing = start..<end
      let data = try fetch(missing)
      guard data.count == missing.count else { throw Failure(L("Leitura incompleta.")) }
      record(missing)
      if !reused { return (data, false) }
      prefix.append(data)
    }
    for bytes in suffix.reversed() { prefix.append(bytes) }
    guard prefix.count == count else { throw Failure(L("Leitura incompleta.")) }
    return (prefix, true)
  }
}
