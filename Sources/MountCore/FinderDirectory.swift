import Foundation
import Synchronization

/// Finder can ask for one name at a time through a synthetic page. A page
/// keeps the original array and an optional sequence of visible offsets.
/// It never needs a second copy of the full directory or a new name index.
struct FinderDirectory: RandomAccessCollection, Sendable {
  let entries: [Entry]
  let offsets: [Int]?
  fileprivate let names: [String: Int]?

  init(entries: [Entry], offsets: [Int]?, names: [String: Int]? = nil) {
    self.entries = entries
    self.offsets = offsets
    self.names = names
  }

  var startIndex: Int { 0 }
  var endIndex: Int { offsets?.count ?? entries.count }
  subscript(position: Int) -> Entry { entries[offsets?[position] ?? position] }
  var materialized: [Entry] { offsets == nil ? entries : Array(self) }

  func position(of original: Int) -> Int? {
    guard let offsets else { return entries.indices.contains(original) ? original : nil }
    var low = 0
    var high = offsets.count
    while low < high {
      let mid = low + (high - low) / 2
      if offsets[mid] < original {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return low < offsets.count && offsets[low] == original ? low : nil
  }

  /// One bounded memo per large DirectoryCache listing. Removing or
  /// refreshing the listing also releases its offsets. Never hold either
  /// lock across a local metadata read, a hash or an array traversal.
  final class IndexCache: Sendable {
    private struct Order: Sendable {
      let mount: UUID
      let path: String
      let offsets: [Int]?
    }
    private let order = Mutex<Order?>(nil)

    func offsets(mount: UUID, path: String, calculate: () -> [Int]?) -> [Int]? {
      if let saved = order.withLock({ $0 }), saved.mount == mount,
        saved.path.utf8.elementsEqual(path.utf8)
      {
        return saved.offsets
      }
      let result = Order(mount: mount, path: path, offsets: calculate())
      let retired = order.withLock { previous in
        let old = previous
        previous = result
        return old
      }
      withExtendedLifetime(retired) {}
      return result.offsets
    }
  }
}

extension Slice where Base == FinderDirectory {
  /// The name index is shared with the corresponding unfiltered listing.
  /// Prove page membership after accounting for every omitted reservation.
  func containsName(_ name: String) -> Bool {
    guard let index = base.names else { return contains { $0.name == name } }
    guard let original = index[name], let visible = base.position(of: original) else {
      return false
    }
    return visible >= startIndex && visible < endIndex
  }
}
