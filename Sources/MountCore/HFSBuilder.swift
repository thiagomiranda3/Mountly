import Foundation

/// Build the two catalog records per entry without keeping the complete
/// B-tree in memory. File data stays in LocalImage's existing extent map.
struct HFSBuilder {
  private struct Folder {
    var origin: (parent: Int, name: Data, stamp: Int)?
    var children = 0
    var directories = 0
  }
  private var folders: [Folder]
  private var catalog: HFSSort
  private let date = Date()
  private let firstFile: Int
  private(set) var nextBlock: Int
  private var files = 0
  private static let b = HFSFormat.block

  init(label: String, directories: Int, reserve: Int64, memoryOnly: Bool) throws {
    guard (1...8192).contains(directories) else { throw CatalogFile.damaged }
    // At 32 KiB per block, the bitmap for 16 TiB and one million
    // objects fits before the 80 MiB mark. Leave room for image probes.
    firstFile = 2560
    nextBlock = firstFile
    folders = Array(repeating: Folder(), count: directories)
    catalog = HFSSort(reserve: reserve, limit: memoryOnly ? .max : 2 << 20)
    let name = try HFSFormat.name(Self.label(label))
    folders[0].origin = (1, name, HFSFormat.stamp(date))
  }

  private static func label(_ text: String) -> String {
    let safe = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = String(safe.prefix(40))
    guard !name.isEmpty, name.utf16.count <= 72,
      !name.contains("/"), !name.contains(":"), !name.utf8.contains(0)
    else { return "Mountly" }
    return name
  }

  private func folderID(_ i: Int) -> Int { i == 0 ? 2 : 15 + i }

  mutating func add(_ entry: Entry, to index: Int, child: Int?) throws {
    guard folders.indices.contains(index) else { throw CatalogFile.damaged }
    let parent = folderID(index)
    let name = try HFSFormat.name(entry.name)
    let stamp = HFSFormat.stamp(entry.modified)
    folders[index].children += 1
    if entry.directory {
      guard let child, child > 0, child != index, folders.indices.contains(child),
        folders[child].origin == nil
      else {
        throw CatalogFile.damaged
      }
      folders[index].directories += 1
      folders[child].origin = (parent, name, stamp)
      return
    }
    guard child == nil, entry.size >= 0, entry.size <= 16 << 40 else { throw CatalogFile.damaged }
    let id = 15 + folders.count + files
    let bytes = Int(entry.size)
    let first = bytes == 0 ? 0 : nextBlock
    nextBlock += (bytes + Self.b - 1) / Self.b
    guard nextBlock <= Int(UInt32.max) else { throw CatalogFile.damaged }
    files += 1
    let item = HFSFormat.item(id, stamp: stamp, folder: false, first: first, bytes: bytes)
    try catalog.add(HFSFormat.key(parent, name), item)
    try catalog.add(
      HFSFormat.key(id, Data(count: 2)), HFSFormat.thread(parent, name, folder: false))
  }

  /// Serialize the complete metadata, excluding unallocated ranges and
  /// remote data. Offsets are absolute within the immutable disk image.
  mutating func finish(
    entries: Int, capacity: EditCapacity? = nil, write: @escaping (Int, Data) throws -> Void
  ) throws -> Int {
    let b = Self.b
    guard files + folders.count - 1 == entries else { throw CatalogFile.damaged }
    for i in folders.indices {
      guard let origin = folders[i].origin else { throw CatalogFile.damaged }
      let id = folderID(i)
      let item = HFSFormat.item(
        id, stamp: origin.stamp, folder: true, count: folders[i].children,
        dirs: folders[i].directories)
      try catalog.add(HFSFormat.key(origin.parent, origin.name), item)
      try catalog.add(
        HFSFormat.key(id, Data(count: 2)),
        HFSFormat.thread(origin.parent, origin.name, folder: true))
    }
    guard catalog.count == 2 * (entries + 1) else { throw CatalogFile.damaged }

    // Leave a gap on both sides of the data, including between the
    // last file and the B-tree, so a metadata probe never fetches bytes.
    let start = nextBlock + 128
    var nodes = 1
    var tree = HFSTree { node in
      try write((start + nodes) * b, node)
      nodes += 1
    }
    try catalog.drain { try tree.insert($0.key, $0.value) }
    try write(start * b, tree.finish())
    // Put new free space after the immutable catalog. Reserve both headers
    // and the larger allocation bitmap without materializing the free blocks.
    let blocks = max(4096, start + nodes + 128) + (capacity?.bytes ?? 0) / b
    let allocation = (blocks + 8 * b - 1) / (8 * b)
    let overflow = allocation + 1
    guard overflow + 128 < firstFile, blocks <= Int(UInt32.max) else { throw CatalogFile.damaged }
    let ranges = [
      0..<(overflow + 1), firstFile..<nextBlock, start..<(start + nodes), (blocks - 1)..<blocks,
    ]
    let free = blocks - ranges.reduce(0) { $0 + $1.count }
    for page in 0..<allocation {
      try Task.checkCancellation()
      let base = page * b * 8
      var bits = Data(count: b)
      for range in ranges {
        let part = range.clamped(to: base..<(base + b * 8))
        guard !part.isEmpty else { continue }
        let lo = part.lowerBound - base
        let hi = part.upperBound - base
        let startByte = lo >> 3
        let endByte = (hi - 1) >> 3
        if startByte == endByte {
          bits[startByte] |= (0xff >> (lo % 8)) & (0xff << (7 - ((hi - 1) % 8)))
        } else {
          bits[startByte] |= 0xff >> (lo % 8)
          bits[endByte] |= 0xff << (7 - ((hi - 1) % 8))
          bits.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            if let p = raw.baseAddress { memset(p + startByte + 1, 255, endByte - startByte - 1) }
          }
        }
      }
      try write((1 + page) * b, bits)
    }
    try write(overflow * b, HFSTree.header())
    let header = HFSFormat.header(
      date: date, files: files, folders: folders.count - 1, next: 15 + folders.count + files,
      blocks: blocks, free: free, allocation: allocation, extents: overflow, catalog: start,
      treeBlocks: nodes)
    try write(1024, header)
    try write(blocks * b - 1024, header)
    return blocks * b
  }
}
