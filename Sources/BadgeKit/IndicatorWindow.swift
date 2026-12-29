import Foundation

/// One window per volume. Keep only recent requests and never retain state
/// for an unbounded folder when the user scrolls through a large catalogue.
package struct IndicatorWindow: Sendable {
  // Logical indices always start at zero. Reuse slots on scroll without
  // shifting all 256 Data values, and immediately release evicted names.
  private struct Order: RandomAccessCollection {
    private var keys = [Data]()
    private var head = 0
    let startIndex = 0
    private(set) var endIndex = 0
    subscript(_ i: Int) -> Data { keys[(head + i) % VisibleItems.limit] }

    mutating func append(_ key: Data) {
      let slot = (head + endIndex) % VisibleItems.limit
      if slot == keys.count { keys.append(key) } else { keys[slot] = key }
      endIndex += 1
    }

    mutating func pop() -> Data {
      let key = keys[head]
      keys[head] = Data()
      head = (head + 1) % VisibleItems.limit
      endIndex -= 1
      return key
    }
  }

  private var order = Order()
  private var items = [Data: FinderMark]()
  private var observed = Set<Data>()
  private var observedBytes = 0
  private var bytes = 0
  private var current: VisibleItems?

  package init() {}

  package var count: Int { items.count }
  package var observing: Bool { !observed.isEmpty }
  package var retainedPathBytes: Int { bytes + observedBytes }
  package var pending: Bool { current == nil }

  /// Returns the evicted paths whose old badges need clearing.
  package mutating func request(_ path: String) -> [String] {
    guard VisibleItems.valid(path) else { return [] }
    let key = Data(path.utf8)
    if items[key] != nil { return [] }
    var clear = [String]()
    while items.count >= VisibleItems.limit || bytes + key.count > VisibleItems.bytes {
      let old = order.pop()
      if items.removeValue(forKey: old) != FinderMark.none {
        clear.append(String(decoding: old, as: UTF8.self))
      }
      bytes -= old.count
    }
    bytes += key.count
    order.append(key)
    items[key] = FinderMark.none
    current = nil
    return clear
  }

  package func mark(_ path: String) -> FinderMark? { items[Data(path.utf8)] }

  package mutating func enter(_ directory: String) {
    if observed.count < VisibleItems.limit, directory.isEmpty || VisibleItems.valid(directory) {
      let key = Data(directory.utf8)
      guard key.count <= VisibleItems.bytes - observedBytes else { return }
      if observed.insert(key).inserted { observedBytes += key.count }
    }
  }

  package mutating func leave(_ directory: String) {
    if let key = observed.remove(Data(directory.utf8)) { observedBytes -= key.count }
    let prefix = Data((directory + "/").utf8)
    var remaining = Order()
    for key in order {
      let parent = key.lastIndex(of: 47).map { Data(key[..<$0]) } ?? Data()
      if (directory.isEmpty || key.starts(with: prefix)) && !observed.contains(parent) {
        items[key] = nil
        bytes -= key.count
        current = nil
      } else {
        remaining.append(key)
      }
    }
    order = remaining
  }

  package mutating func snapshot() -> VisibleItems {
    let view = VisibleItems(order.map { String(decoding: $0, as: UTF8.self) })
    current = view
    return view
  }

  /// A stale reply never applies to a later directory, even if the visible
  /// names happen to be identical after ejecting and reconnecting.
  package mutating func update(_ data: Data) -> [(String, FinderMark)] {
    guard let current, let marks = current.read(data) else { return [] }
    var changes = [(String, FinderMark)]()
    for (key, value) in zip(order, marks) where items[key] != value {
      items[key] = value
      changes.append((String(decoding: key, as: UTF8.self), value))
    }
    return changes
  }

  package mutating func reset() -> [String] {
    current = nil
    var clear = [String]()
    for key in order where items[key] != FinderMark.none {
      clear.append(String(decoding: key, as: UTF8.self))
      items[key] = FinderMark.none
    }
    return clear
  }
}
