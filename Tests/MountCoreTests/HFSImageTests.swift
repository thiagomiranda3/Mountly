import Foundation
import Testing

@testable import MountCore

private func field(_ data: Data, _ offset: Int, _ length: Int) -> Int {
  var value = 0
  for byte in data.dropFirst(offset).prefix(length) { value = value * 256 + Int(byte) }
  return value
}

@Test func hfsCopiesRemainEditableOutsideTheReadOnlyVolume() {
  #expect(field(HFSFormat.item(16, stamp: 0, folder: true), 42, 2) == 0o40755)
  #expect(field(HFSFormat.item(17, stamp: 0, folder: false), 42, 2) == 0o100644)
}

@Test func hfsBinaryNamesFollowMacSpelling() throws {
  #expect(try HFSFormat.name("Café") == HFSFormat.name("Cafe\u{301}"))
  #expect(try HFSFormat.name("Å") == Data([0, 1, 0x21, 0x2b]))
  let emoji = try HFSFormat.name("📍")
  #expect(emoji == Data([0, 2, 0xd8, 0x3d, 0xdc, 0xcd]))
  #expect(try HFSFormat.name(String(repeating: "a", count: 255)).count == 512)
  #expect(throws: Failure.self) { try HFSFormat.name(String(repeating: "Ǖ", count: 86)) }
  for bad in ["a/b", "a\0b", String(repeating: "a", count: 256)] {
    #expect(throws: Failure.self) { try HFSFormat.name(bad) }
  }
  #expect(HFSFormat.stamp(.init(timeIntervalSince1970: 0)) == 2_082_844_800)
  #expect(HFSFormat.stamp(.distantFuture) == Int(UInt32.max))
  #expect(HFSFormat.stamp(.distantPast) == 0)
}

@Test(arguments: [1024, Int.max])
func hfsSortPreservesEachNameAndExtent(_ limit: Int) throws {
  var sorter = HFSSort(reserve: 0, limit: limit)
  let names = [
    "z", "Alpha", "alpha", "alpha0", "👩🏽‍💻", "@", "été", "ß", "Æ", "𝄞", "日本語", "🍏", "A", "é", "Ǖ", "❤️",
  ]
  var expected = [(Int, [UInt16], Int)]()
  for parent in (2...15).reversed() {
    for (i, name) in names.enumerated() {
      let id = 100 * parent + i
      let payload = HFSFormat.item(id, stamp: 1, folder: false, first: id + 100, bytes: 2 * id)
      let binary = try HFSFormat.name(name)
      try sorter.add(HFSFormat.key(parent, binary), payload)
      expected.append((parent, Array(name.decomposedStringWithCanonicalMapping.utf16), id))
    }
  }
  expected.sort { $0.0 == $1.0 ? $0.1.lexicographicallyPrecedes($1.1) : $0.0 < $1.0 }
  var index = 0
  try sorter.drain { row in
    let (parent, units, id) = expected[index]
    try #require(field(row.key, 2, 4) == parent)
    try #require(field(row.key, 6, 2) == units.count)
    let stored = units.indices.map { UInt16(field(row.key, 8 + $0 * 2, 2)) }
    try #require(stored == units && field(row.value, 8, 4) == id)
    try #require(field(row.value, 88, 8) == 2 * id && field(row.value, 104, 4) == id + 100)
    index += 1
  }
  #expect(index == expected.count)
}

@Test func hfsDuplicateAndUnlinkedDirectoriesRefused() throws {
  let item = HFSFormat.item(16, stamp: 0, folder: false)
  var sorter = HFSSort(reserve: 0, limit: 64)
  for name in ["café", "cafe\u{301}"] {
    try sorter.add(HFSFormat.key(2, HFSFormat.name(name)), item)
  }
  #expect(throws: Failure.self) { try sorter.drain { _ in } }
  var missing = try HFSBuilder(label: "Empty", directories: 2, reserve: 0, memoryOnly: false)
  #expect(throws: Failure.self) { try missing.finish(entries: 1) { _, _ in } }
  let sub = Entry(name: "Tree", directory: true)
  try missing.add(sub, to: 0, child: 1)
  #expect(throws: Failure.self) { try missing.add(sub, to: 0, child: 1) }
}

@Test func hfsLargeExtentsHaveMatchingHeadersAndExactAllocation() throws {
  var builder = try HFSBuilder(label: "Capacity", directories: 1, reserve: 0, memoryOnly: true)
  let n = Int64(1) << 35
  try builder.add(Entry(name: "Arquivo", size: n), to: 0, child: nil)
  var regions = [Int: Data]()
  let size = try builder.finish(entries: 1) { start, data in
    try #require(regions.updateValue(data, forKey: start) == nil)
  }
  let head = try #require(regions[1024])
  #expect(head == regions[size - 1024])
  #expect(field(head, 0, 4) == 0x4858_0005)
  let block = field(head, 40, 4)
  #expect(size == field(head, 44, 4) * block)
  let pages = field(head, 132, 4)
  #expect(pages > 1)
  var marked = 0
  for i in 1...pages {
    let data = try #require(regions[i * block])
    marked += data.reduce(0) { $0 + $1.nonzeroBitCount }
  }
  #expect(marked + field(head, 48, 4) == size / block)
  #expect(marked == Int(n) / block + 2 + pages + 1 + field(head, 284, 4))
}

#if DEBUG || MOUNTLY_BENCH
  @Test func hfsOnlyReplacesWideReadOnlyLayouts() throws {
    let empty = try LocalImage.directoryTestImage([], editing: true)
    #expect(empty.isHFS && empty.container == nil)
    let tiny = (0..<128).map { Entry(name: "seed-\($0)", size: 42) }
    let wide = (0..<4096).map { Entry(name: "item-\($0)", size: 41) }
    let small = try LocalImage.directoryTestImage(tiny)
    #expect(!small.isHFS)
    let bytes = try PropertyListEncoder().encode(small)
    #expect(try PropertyListDecoder().decode(LocalImage.self, from: bytes).fileSystem == "exfat")
    let image = try LocalImage.directoryTestImage(wide)
    #expect(image.isHFS)
    #expect(image.fileSystem == "hfs")
    #expect(throws: (any Error).self) { try PropertyListEncoder().encode(image) }
  }
#endif

#if DEBUG || MOUNTLY_BENCH
  @Test func hfsEditableMapsAreSelfContainedAndCannotOpenAsExFAT() throws {
    let items = (0..<8256).map { Entry(name: "file-\($0)", size: $0.isMultiple(of: 257) ? 99 : 0) }
    let image = try LocalImage.directoryTestImage(items, editing: true)
    try #require(image.isHFS && image.container == nil && !image.usesTemporaryIndex)
    let saved = try PropertyListEncoder().encode(image)
    let decoder = PropertyListDecoder()
    let loaded = try decoder.decode(LocalImage.self, from: saved)
    #expect(loaded.isHFS && loaded.size == image.size && loaded.container == image.container)
    #expect(loaded.originals == image.originals)
    #expect(try PropertyListEncoder().encode(loaded) == saved)
    let replacement = try loaded.expanded(label: "Bigger", to: .large)
    #expect(replacement.isHFS && replacement.container == image.container)
    #expect(replacement.size == loaded.size + (32 << 30))
    #expect(replacement.originals == loaded.originals)
    struct Legacy: Decodable {
      struct Extent: Decodable { let start: Int }
      let extents: [Extent]
    }
    #expect(throws: DecodingError.self) { try decoder.decode(Legacy.self, from: saved) }
    let old = try LocalImage.directoryTestImage(items, editing: true, legacy: true)
    let legacy = try PropertyListEncoder().encode(old)
    let prior = try decoder.decode(LocalImage.self, from: legacy)
    #expect(try decoder.decode(Legacy.self, from: legacy).extents.first?.start == 0)
    #expect(!prior.isHFS && prior.originals == image.originals)
    let larger = try prior.expanded(label: "More", to: .large)
    #expect(!larger.isHFS && prior.container != nil && prior.container == larger.container)
  }

  @Test func hfsRefusesPartialAndAmbiguousSectorMaps() throws {
    let items = (0..<600).map { Entry(name: "row-\($0)", size: $0 == 7 ? 1 : 0) }
    let volume = try LocalImage.directoryTestImage(items, editing: true)
    let saved = try PropertyListEncoder().encode(volume)
    let original = try #require(
      PropertyListSerialization.propertyList(
        from: saved, format: nil) as? [String: Any])
    let extents = try #require(original["hfsxV1"] as? [[String: Any]])
    func reject(_ alter: (inout [String: Any]) -> Void) throws {
      var object = original
      alter(&object)
      let bytes = try PropertyListSerialization.data(
        fromPropertyList: object, format: .binary, options: 0)
      #expect(throws: Failure.self) {
        try PropertyListDecoder().decode(LocalImage.self, from: bytes)
      }
    }
    try reject { $0["extents"] = extents }
    try reject { $0["extents"] = $0.removeValue(forKey: "hfsxV1") }
    try reject { $0["size"] = Int.max }
    try reject { $0["hfsxV1"] = Array(extents.dropLast()) }
    try reject { $0["hfsxV1"] = Array(extents.dropFirst()) }
    let data = try #require(extents.firstIndex { ($0["source"] as? [String: Any])?["file"] != nil })
    try reject { value in
      var list = extents
      list.remove(at: data)
      value["hfsxV1"] = list
    }
    try reject { value in
      var list = extents
      list[data]["source"] = ["file": ["_0": Int.max, "_1": -1]]
      value["hfsxV1"] = list
    }
    try reject { value in
      var list = extents
      list[1]["source"] = ["indexPage": ["_0": 0]]
      value["hfsxV1"] = list
    }
  }
#endif
