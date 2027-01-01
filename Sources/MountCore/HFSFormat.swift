import Foundation

extension Data {
  fileprivate mutating func hput(_ offset: Int, _ value: Int, _ width: Int = 4) {
    for i in 0..<width {
      self[offset + width - 1 - i] = UInt8(truncatingIfNeeded: value >> (8 * i))
    }
  }
}

/// Base HFSX catalog. Node descriptor, key, offset and bitmap fields
/// follow Apple TN1150 and the macOS SDK hfs_format.h structures.
struct HFSTree {
  static let bytes = 32768
  private let emit: (Data) throws -> Void
  private var nextID = 1
  private var leafRecords = 0
  private var height = 1
  private var buffer = Data(count: Self.bytes)
  private var used = 14
  private var records = 0
  private var levelFirst = 1
  private var children = [(key: Data, id: Int)]()
  init(emit: @escaping (Data) throws -> Void) { self.emit = emit }

  private mutating func flush(last: Bool) throws {
    guard records > 0, nextID <= (Self.bytes - 256) * 8 - 1 else { throw CatalogFile.damaged }
    buffer.hput(0, last ? 0 : nextID + 1)
    buffer.hput(4, nextID == levelFirst ? 0 : nextID - 1)
    buffer[8] = height == 1 ? 255 : 0
    buffer[9] = UInt8(height)
    buffer.hput(10, records, 2)
    buffer.hput(Self.bytes - 2 * (records + 1), used, 2)
    try Task.checkCancellation()
    try emit(buffer)
    nextID += 1
    buffer = Data(count: Self.bytes)
    used = 14
    records = 0
  }
  mutating func insert(_ key: Data, _ value: Data) throws {
    // The offset table grows backwards and includes an extra free-space offset.
    let need = key.count + value.count
    guard need <= 1200 && need.isMultiple(of: 2) else { throw CatalogFile.damaged }
    if used + need + 2 * (records + 2) > Self.bytes { try flush(last: false) }
    if records == 0 { children.append((Data(key), nextID)) }
    buffer.hput(Self.bytes - 2 * (records + 1), used, 2)
    buffer.replaceSubrange(used..<(used + key.count), with: key)
    used += key.count
    buffer.replaceSubrange(used..<(used + value.count), with: value)
    used += value.count
    if height == 1 { leafRecords += 1 }
    records += 1
  }
  mutating func finish() throws -> Data {
    try flush(last: true)
    let lastLeaf = nextID - 1
    while children.count > 1 {
      let layer = children
      children = []
      height += 1
      levelFirst = nextID
      for node in layer {
        var pointer = Data(count: 4)
        pointer.hput(0, node.id)
        try insert(node.key, pointer)
      }
      try flush(last: true)
    }
    return Self.header(
      nodes: nextID, height: height, entries: leafRecords, first: 1, last: lastLeaf)
  }
  /// An empty extents overflow file still owns a B-tree header node.
  static func header(
    nodes: Int = 1, height: Int = 0, entries: Int = 0, first: Int = 0, last: Int = 0
  ) -> Data {
    var block = Data(count: bytes)
    block[8] = 1
    block.hput(10, 3, 2)
    block.hput(14, height, 2)
    block.hput(16, nodes - 1)
    block.hput(20, entries)
    block.hput(24, first)
    block.hput(28, last)
    block.hput(32, bytes, 2)
    block.hput(34, height == 0 ? 10 : 516, 2)
    block.hput(36, nodes)
    block.hput(46, bytes)
    block[51] = height == 0 ? 0 : 0xbc
    block.hput(52, height == 0 ? 2 : 6)
    // The header, the B-tree user record and the map start at 14, 120 and 248.
    // The one-GiB metadata limit fits the node map in this header.
    for i in 0..<nodes { block[248 + (i >> 3)] |= 128 >> (i % 8) }
    for (i, offset) in [14, 120, 248, bytes - 8].enumerated() {
      block.hput(bytes - 2 * (i + 1), offset, 2)
    }
    return block
  }
}

/// On-disk fields for HFSX version 5 with kHFSBinaryCompare. We build an
/// immutable base image. The filesystem driver owns edits in the overlay.
enum HFSFormat {
  static let block = 32768
  private static let epoch = 2_082_844_800
  // macOS reports pre-1970 HFS+ dates (including missing remote dates)
  // as time_t zero. Match stat/getattrlistbulk when comparing the base
  // image, without changing catalog bytes or saved remote timestamps.
  static func unixTime(_ date: Date) -> Int { max(0, stamp(date) - epoch) }
  static func stamp(_ date: Date) -> Int {
    // HFS+ counts whole seconds since the start of 1904.
    let seconds = date.timeIntervalSince1970
    return seconds.isFinite ? Int(max(0, min(4_294_967_295, seconds + Double(epoch)))) : 0
  }
  static func matches(_ header: Data, size: Int) -> Bool {
    guard header.count == 512 else { return false }
    func number(_ offset: Int) -> Int {
      header[offset..<(offset + 4)].reduce(0) { $0 * 256 + Int($1) }
    }
    return number(0) == 0x4858_0005 && number(40) == block && number(44) * block == size
  }
  static func name(_ text: String) throws -> Data {
    // Follow the system's file name decomposition, including HFS exclusions.
    let stored =
      text.utf8.allSatisfy({ $0 < 128 })
      ? text
      : String(cString: FileManager.default.fileSystemRepresentation(withPath: text))
    let n = stored.utf16
    guard text == stored, n.count <= 255, !text.utf8.contains(0), !text.utf8.contains(47) else {
      throw Compatibility.failure(
        L("O nome não cabe no catálogo do disco local após a normalização do macOS."), at: text,
        network: false)
    }
    var body = Data(count: 2 + n.count * 2)
    body.hput(0, n.count, 2)
    for (i, c) in n.enumerated() { body.hput(2 + i * 2, Int(c), 2) }
    return body
  }
  static func key(_ parent: Int, _ name: Data) -> Data {
    var data = Data(count: 6)
    data.hput(0, 4 + name.count, 2)
    data.hput(2, parent)
    data.append(name)
    return data
  }
  static func fork(_ data: inout Data, at: Int, first: Int, blocks: Int, bytes: Int, clump: Int = 0)
  {
    data.hput(at, bytes, 8)
    data.hput(at + 8, clump)
    data.hput(at + 12, blocks)
    data.hput(at + 16, first)
    data.hput(at + 20, blocks)
  }
  static func item(
    _ id: Int, stamp: Int, folder: Bool, count: Int = 0, dirs: Int = 0, first: Int = 0,
    bytes: Int = 0
  ) -> Data {
    var out = Data(count: folder ? 88 : 248)
    out.hput(0, folder ? 1 : 2, 2)
    out.hput(2, folder ? 16 : 2, 2)
    out.hput(4, count)
    out.hput(8, id)
    for i in [12, 16, 20, 24] { out.hput(i, stamp) }
    out.hput(32, Int(getuid()))
    out.hput(36, Int(getgid()))
    // Read-only is enforced by the mount. Finder and ditto preserve
    // these permissions when copying to an ordinary writable disk.
    out.hput(42, folder ? 0o40755 : 0o100644, 2)
    if folder {
      out.hput(84, dirs)
    } else {
      fork(&out, at: 88, first: first, blocks: (bytes + block - 1) / block, bytes: bytes)
    }
    return out
  }
  static func thread(_ parent: Int, _ name: Data, folder: Bool) -> Data {
    var d = Data(count: 8)
    d.hput(0, folder ? 3 : 4, 2)
    d.hput(4, parent)
    d.append(name)
    return d
  }
  static func header(
    date: Date, files: Int, folders: Int, next: Int, blocks: Int, free: Int, allocation: Int,
    extents: Int, catalog: Int, treeBlocks: Int
  ) -> Data {
    let stamp = stamp(date)
    var header = Data(count: 512)
    header.hput(0, 0x4858_0005)
    header.hput(4, 0x100)
    header.hput(8, 0x3130_2e30)
    for i in [16, 20, 28] { header.hput(i, stamp) }
    header.hput(32, files)
    header.hput(36, folders)
    header.hput(40, block)
    header.hput(44, blocks)
    header.hput(48, free)
    header.hput(52, extents + 1)
    header.hput(56, block)
    header.hput(60, block)
    header.hput(64, next)
    header.hput(68, 1)
    header.hput(72, 1, 8)
    header.hput(104, Int.random(in: 1...Int(UInt32.max)))
    header.hput(108, Int.random(in: 1...Int(UInt32.max)))
    fork(&header, at: 112, first: 1, blocks: allocation, bytes: allocation * block, clump: block)
    fork(&header, at: 192, first: extents, blocks: 1, bytes: block, clump: block)
    fork(
      &header, at: 272, first: catalog, blocks: treeBlocks, bytes: treeBlocks * block, clump: block)
    return header
  }
}
