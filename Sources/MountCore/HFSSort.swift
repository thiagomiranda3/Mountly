import Foundation

/// A catalog key is (parent CNID, binary UTF-16 name). Its bytes also
/// include two lengths, which do not take part in the HFSX comparison.
/// Keys have already been converted to the Mac's decomposed spelling.
struct HFSRow {
  let key: Data
  let value: Data

  static func precedes(_ a: Self, _ b: Self) -> Bool {
    a.key.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
      b.key.withUnsafeBytes { (right: UnsafeRawBufferPointer) in
        guard left.count >= 8, right.count >= 8, let l = left.baseAddress, let r = right.baseAddress
        else { return left.count < right.count }
        let order = memcmp(l + 2, r + 2, 4)
        if order != 0 { return order < 0 }
        let name = memcmp(l + 8, r + 8, min(left.count, right.count) - 8)
        return name < 0 || (name == 0 && left.count < right.count)
      }
    }
  }
}

/// Sort by catalog key even for a paged server that does not promise order.
/// Spill sorted runs into a private unlinked file. Each cursor owns at most
/// one independently verified page. Never trust a temporary offset or an
/// unverified name to choose which remote bytes are exposed at an extent.
struct HFSSort {
  private let reserve: Int64
  private let limit: Int
  private var file: CatalogFile?
  private var current = [HFSRow]()
  private var buffered = 0
  private var runs = [[CatalogFile.Slice]]()
  private(set) var count = 0

  init(reserve: Int64, limit: Int = 2 << 20) {
    self.reserve = reserve
    self.limit = limit
  }

  mutating func add(_ key: Data, _ value: Data) throws {
    guard (8...518).contains(key.count), (10...520).contains(value.count),
      key.count.isMultiple(of: 2), value.count.isMultiple(of: 2)
    else { throw CatalogFile.damaged }
    if count.isMultiple(of: 512) { try Task.checkCancellation() }
    current.append(HFSRow(key: key, value: value))
    buffered += key.count + value.count + MemoryLayout<HFSRow>.stride
    count += 1
    if buffered >= limit { try spill() }
  }

  private mutating func spill() throws {
    guard !current.isEmpty else { return }
    let storage = try file ?? CatalogFile(keepFree: reserve)
    file = storage
    current.sort(by: HFSRow.precedes)
    var pages = [CatalogFile.Slice]()
    var page = Data()
    let capacity = 16 << 10
    page.reserveCapacity(capacity)
    for row in current {
      let n = row.key.count + row.value.count
      if page.count + n + 2 > capacity {
        try Task.checkCancellation()
        pages.append(try storage.append(page))
        page.removeAll(keepingCapacity: true)
      }
      page.append(UInt8(n >> 8))
      page.append(UInt8(truncatingIfNeeded: n))
      page.append(row.key)
      page.append(row.value)
    }
    if !page.isEmpty { pages.append(try storage.append(page)) }
    current.removeAll(keepingCapacity: true)
    runs.append(pages)
    buffered = 0
  }

  mutating func drain(_ accept: (HFSRow) throws -> Void) throws {
    var previous: HFSRow?
    var visited = 0
    func deliver(_ row: HFSRow) throws {
      if visited.isMultiple(of: 256) { try Task.checkCancellation() }
      guard previous.map({ HFSRow.precedes($0, row) }) ?? true else { throw CatalogFile.damaged }
      try accept(row)
      previous = row
      visited += 1
    }
    if let file {
      try spill()
      var cursors = try runs.map { try Run(file, $0) }
      // Maintain just the active minimum in a binary heap. Consecutive
      // keys usually belong to the same run, especially the thread records.
      func sink(_ root: Int) {
        var i = root
        while true {
          let a = i * 2 + 1
          guard a < cursors.count else { return }
          let b = a + 1
          let j = b < cursors.count && HFSRow.precedes(cursors[b].row, cursors[a].row) ? b : a
          if !HFSRow.precedes(cursors[j].row, cursors[i].row) { return }
          cursors.swapAt(i, j)
          i = j
        }
      }
      for i in (0..<(cursors.count / 2)).reversed() { sink(i) }
      while let first = cursors.first {
        try deliver(first.row)
        if try !first.advance() {
          cursors.swapAt(0, cursors.count - 1)
          cursors.removeLast()
        }
        if !cursors.isEmpty { sink(0) }
      }
    } else {
      current.sort(by: HFSRow.precedes)
      for row in current { try deliver(row) }
    }
    guard visited == count else { throw CatalogFile.damaged }
    current = []
    runs = []
    self.file = nil
  }

  private final class Run {
    let file: CatalogFile
    var pages: ArraySlice<CatalogFile.Slice>
    var data = Data()
    var row = HFSRow(key: Data(), value: Data())
    init(_ file: CatalogFile, _ pages: [CatalogFile.Slice]) throws {
      self.file = file
      self.pages = pages[...]
      guard try advance() else { throw CatalogFile.damaged }
    }
    func advance() throws -> Bool {
      if data.isEmpty {
        guard let page = pages.popFirst() else { return false }
        data = try file.read(page)
      }
      let start = data.startIndex
      guard data.count >= 10 else { throw CatalogFile.damaged }
      let size = Int(data[start]) << 8 | Int(data[start + 1])
      let keySize = 2 + (Int(data[start + 2]) << 8 | Int(data[start + 3]))
      guard (8...518).contains(keySize), (10...520).contains(size - keySize), size <= data.count - 2
      else {
        throw CatalogFile.damaged
      }
      let key = start + 2
      let value = key + keySize
      let end = key + size
      row = HFSRow(key: data[key..<value], value: data[value..<end])
      data = data[end...]
      return true
    }
  }
}
