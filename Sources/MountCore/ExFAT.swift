import Foundation

// Read-only exFAT metadata. Sector and directory layouts follow
// https://learn.microsoft.com/windows/win32/fileio/exfat-specification
// Only the root, bitmap and up-case table have FAT chains. Files and
// subdirectories are contiguous. Unmapped sectors read as zeros.
extension Data {
  fileprivate mutating func le(_ at: Int, _ n: Int, _ count: Int = 4) {
    for i in 0..<count { self[at + i] = UInt8(truncatingIfNeeded: n >> (8 * i)) }
  }
}
private func rotate<T: FixedWidthInteger & UnsignedInteger>(_ n: T, _ byte: UInt8) -> T {
  ((n >> 1) | (n << (T.bitWidth - 1))) &+ T(byte)
}
enum ExFAT {
  /// Shared by initial layout and the capacity check on a closed legacy disk.
  struct Geometry {
    let block: Int
    let count: Int
    var fatSectors: Int { (count + 2 + 127) / 128 }
    var heap: Int { ((128 + fatSectors + 127) / 128) * 128 }
    var size: Int { position(count + 2) }

    func position(_ cluster: Int) -> Int { heap * 512 + (cluster - 2) * block }
    func blocks(_ bytes: Int) -> Int { (bytes + block - 1) / block }

    init(
      folders: [LocalImage.Directory], total: Int, entries: Int, editing: Bool,
      capacity: EditCapacity
    ) throws {
      var width = editing ? 128 << 10 : 32 << 10
      while total / width > 262_144 && width < 1 << 20 { width *= 2 }
      var bytes = 0
      for folder in folders {
        guard folder.bytes >= 0, folder.bytes <= (16 << 40) - bytes else {
          throw CatalogFile.damaged
        }
        bytes += folder.bytes
      }
      // Leave room for alignment, allocation metadata and probes near both ends.
      block = width
      func units(_ length: Int) -> Int { (length + width - 1) / width }
      count = max(
        units(64 << 20),
        units(total) + entries + units(bytes) + units(editing ? capacity.bytes : 16 << 20) + 64)
    }
  }

  static func unixTime(_ date: Date) -> Int {
    let seconds = date.timeIntervalSince1970
    return Int(max(315_532_800, min(4_354_819_199, seconds))) / 2 * 2
  }

  private static let upper: [UInt16] = (0...65535).map { i in
    guard let scalar = Unicode.Scalar(i) else { return UInt16(i) }
    let chars = scalar.properties.uppercaseMapping.utf16
    return chars.count == 1 ? chars.first! : UInt16(i)
  }
  static let table = upper.withUnsafeBytes { Data($0) }  // macOS runs little-endian
  private static let tableSum = table.reduce(UInt32(0), rotate)
  private static let forbidden = CharacterSet(charactersIn: "\"*/:<>?\\|")
  static func foldedName(_ name: String) -> String {
    String(decoding: name.utf16.map { upper[Int($0)] }, as: UTF16.self)
  }
  static func validate(_ items: [Entry], in folder: String = "") throws {
    if let first = items.first, try pathParts(folder).count >= 128 {
      throw Compatibility.failure(
        L("Limite de 128 componentes no caminho."), at: folder.appendingRemote(first.name),
        network: false)
    }
    var names = [String: Int](minimumCapacity: items.count)
    for (index, item) in items.enumerated() {
      if index.isMultiple(of: 512) { try Task.checkCancellation() }
      let name = item.name
      guard validComponent(name), name.rangeOfCharacter(from: forbidden) == nil,
        name.last != ".", name.last != " ", item.size >= 0
      else {
        throw Compatibility.failure(
          L("Nome ou tamanho incompatível com exFAT."), at: folder.appendingRemote(name))
      }
      let key = foldedName(name)
      if let prior = names.updateValue(index, forKey: key) {
        throw Compatibility.collision(in: folder, items[prior].name, name)
      }
    }
  }
  static func boot(sectors: Int, fatSectors: Int, heap: Int, clusters: Int, root: Int, block: Int)
    -> Data
  {
    var d = Data(count: 6144)
    d.replaceSubrange(0..<11, with: [0xeb, 0x76, 0x90] + Array("EXFAT   ".utf8))
    d.le(72, sectors, 8)
    d.le(80, 128)
    d.le(84, fatSectors)
    d.le(88, heap)
    d.le(92, clusters)
    d.le(96, root)
    d.le(100, Int.random(in: 1...0xffff_ffff))
    d.le(104, 256, 2)
    d[108] = 9
    d[109] = UInt8(block.trailingZeroBitCount - 9)
    d[110] = 1
    d[111] = 128
    d[112] = 255
    d.replaceSubrange(120..<510, with: repeatElement(UInt8(244), count: 390))
    for i in 0...8 { d.le(i * 512 + 510, 0xaa55, 2) }
    var sum: UInt32 = 0
    for i in 0..<5632 where i != 106 && i != 107 && i != 112 { sum = rotate(sum, d[i]) }
    for i in stride(from: 5632, to: 6144, by: 4) { d.le(i, Int(sum)) }
    return d + d
  }
  static func fat(root: Int, end: Int, upcase: Int) -> Data {
    var data = Data(count: end * 4)
    data.le(0, 0xffff_fff8)
    data.le(4, 0xffff_ffff)
    for chain in [2..<upcase, upcase..<root, root..<end] {
      for cluster in chain {
        data.le(cluster * 4, cluster + 1 == chain.upperBound ? 0xffff_ffff : cluster + 1)
      }
    }
    return data
  }
  static func header(label: String, bitmapBytes: Int, upcase: Int) -> Data {
    var d = Data(count: 96)
    var name = String()
    for ch in label {
      let next = String(ch)
      if name.utf16.count + next.utf16.count > 11 { break }
      name += next.rangeOfCharacter(from: forbidden) == nil ? next : "-"
    }
    name = name.trimmingCharacters(in: .whitespaces)
    if name.isEmpty { name = "Mountly" }
    d[0] = 0x83
    d[1] = UInt8(name.utf16.count)
    for (i, c) in name.utf16.enumerated() { d.le(2 + i * 2, Int(c), 2) }
    d[32] = 0x81
    d.le(52, 2)
    d.le(56, bitmapBytes, 8)
    d[64] = 0x82
    d.le(68, Int(tableSum))
    d.le(84, upcase)
    d.le(88, table.count, 8)
    return d
  }
  static func recordSize(_ item: Entry) -> Int {
    (2 + (item.name.utf16.count + 14) / 15) * 32
  }
  static func append(_ item: Entry, first: Int, bytes: Int, to data: inout Data) {
    let start = data.count
    let count = recordSize(item)
    data.append(Data(count: count))
    data[start] = 0x85
    data[start + 1] = UInt8(count / 32 - 1)
    data[start + 4] = item.directory ? 0x10 : 0x20
    var time = time_t(unixTime(item.modified))
    var t = tm()
    gmtime_r(&time, &t)
    let day = (Int(t.tm_year) - 80) * 512 + (Int(t.tm_mon) + 1) * 32 + Int(t.tm_mday)
    let stamp = day * 65536 + Int(t.tm_hour) * 2048 + Int(t.tm_min) * 32 + Int(t.tm_sec) / 2
    for i in [8, 12, 16] { data.le(start + i, stamp) }
    for i in 22...24 { data[start + i] = 0x80 }
    data[start + 32] = 0xc0
    data[start + 33] = bytes > 0 ? 3 : 1
    data[start + 35] = UInt8(item.name.utf16.count)
    data.le(start + 40, bytes, 8)
    data.le(start + 52, first)
    data.le(start + 56, bytes, 8)
    var hash: UInt16 = 0
    for (i, c) in item.name.utf16.enumerated() {
      let base = start + 64 + i / 15 * 32
      data[base] = 0xc1
      data.le(base + 2 + (i % 15) * 2, Int(c), 2)
      let u = upper[Int(c)]
      hash = rotate(rotate(hash, UInt8(truncatingIfNeeded: u)), UInt8(u >> 8))
    }
    data.le(start + 36, Int(hash), 2)
    var sum: UInt16 = 0
    for i in 0..<count where i != 2 && i != 3 { sum = rotate(sum, data[start + i]) }
    data.le(start + 2, Int(sum), 2)
  }
}
