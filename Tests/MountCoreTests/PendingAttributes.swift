import Foundation
import Testing

@testable import MountCore

// Exercise the layout returned by Darwin itself. The file is in the test
// directory, outside the user's recovery area.
@Test func pendingAttributesReadOnlyCompleteRecords() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  let child = root.appendingPathComponent("relatório de edição 🇧🇷")
  try fm.createDirectory(at: child, withIntermediateDirectories: false)
  let state = try Journal.checkedDirectory(at: root.path)
  let initial = try #require(state)
  var words = [UInt64](repeating: 0, count: 1024)
  try CheckedDirectory.withDirectory(root, initial: initial) { fd in
    try words.withUnsafeMutableBytes { raw in
      var request = attrlist()
      request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
      request.commonattr = PendingAttributes.required
      let count = getattrlistbulk(
        fd, &request, raw.baseAddress, raw.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
      try #require(count == 1)
    }
  }
  let size = words.withUnsafeBytes { Int($0.load(as: UInt32.self)) }
  try #require(size >= 64 && size <= words.count * 8)
  let original = words.withUnsafeBytes { Data($0.prefix(size)) }
  func unpack(_ data: Data, count: Int = 1) throws -> [PendingWindow.Item] {
    var items = [PendingWindow.Item]()
    try data.withUnsafeBytes { raw in
      try PendingAttributes.parse(raw, count: count) { items.append($0) }
    }
    return items
  }
  let unpacked = try unpack(original)
  let first = try #require(unpacked.first)
  #expect(first.name == child.lastPathComponent)
  #expect(first.directory)
  #expect(try unpack(original + original, count: 2).count == 2)
  #expect(throws: Failure.self) { try unpack(original.dropLast()) }
  #expect(throws: Failure.self) { try unpack(original, count: -1) }
  #expect(throws: Failure.self) { try unpack(original, count: 2) }
  #expect(throws: Failure.self) { try unpack(original + original.dropLast(), count: 2) }

  // Packed result contains length, returned fields, per-item error, name
  // reference, object type, time, then the variable-length name.
  let error = 4 + MemoryLayout<attribute_set_t>.size
  let name = error + 4
  let ref = original.withUnsafeBytes {
    $0.loadUnaligned(fromByteOffset: name, as: attrreference_t.self)
  }
  let offset = name + Int(ref.attr_dataoffset)
  let end = offset + Int(ref.attr_length) - 1
  try #require(offset >= 56 && offset < end && end < size)
  for (whereTo, value) in [
    (0, UInt32(0)), (0, UInt32(size - 1)), (4, UInt32(0)), (error, UInt32(EIO)),
    (name, UInt32(0)), (name + 4, UInt32(0)), (name + 4, UInt32(size)),
  ] {
    var bad = original
    bad.withUnsafeMutableBytes { $0.storeBytes(of: value, toByteOffset: whereTo, as: UInt32.self) }
    #expect(throws: Failure.self) { try unpack(bad) }
  }
  for (whereTo, value) in [(offset, 0), (offset, 47), (offset, 255), (end, 1)] {
    var bad = original
    bad[whereTo] = UInt8(value)
    #expect(throws: Failure.self) { try unpack(bad) }
  }
}

@Test func pendingAttributesRestartUnsupportedDiscardPartialReadAndRejectChanges() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let id = UUID()
  try Journal.prepareDirectory(for: id, base: root)
  let directory = root.appendingPathComponent(id.uuidString)
  let data = Data("keep both copies".utf8)
  let file = directory.appendingPathComponent("original")
  try data.write(to: file)
  try data.write(to: directory.appendingPathComponent(".DS_Store"))
  try fm.createDirectory(
    at: directory.appendingPathComponent(".hidden"), withIntermediateDirectories: false)
  try fm.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: file)
  let actual = try Journal.page(id, index: 0, limit: 12, base: root)
  let partial = PendingWindow.Item(name: "partial", created: .distantFuture, directory: true)
  let second = try Journal.page(id, index: 0, limit: 12, base: root) { _, visit in
    try visit(partial)
    return false
  }
  #expect(second.total == 3)
  #expect(second.rows == actual.rows)
  #expect(Set(second.rows.map(\.lastPathComponent)) == ["original", ".hidden", "link"])
  #expect(second.rows.filter(\.hasDirectoryPath).map(\.lastPathComponent) == [".hidden"])
  #expect(throws: Failure.self) { try Journal.page(id, index: 0, limit: 0, base: root) }
  for count in [0, 1, 4] {
    #expect(throws: Failure.self) {
      try Journal.page(id, index: 0, limit: 12, base: root) { _, visit in
        for _ in 0..<count { try visit(partial) }
        return true
      }
    }
  }
  let read = Task {
    try Journal.page(id, index: 0, limit: 12, base: root) { _, visit in
      try visit(partial)
      withUnsafeCurrentTask { $0?.cancel() }
      return false
    }
  }
  await #expect(throws: CancellationError.self) { try await read.value }
  let moved = root.appendingPathComponent("kept")
  #expect(throws: Failure.self) {
    try Journal.page(id, index: 0, limit: 12, base: root) { fd, visit in
      let complete = try PendingAttributes.read(fd, consume: visit)
      try fm.moveItem(at: directory, to: moved)
      try fm.createDirectory(at: directory, withIntermediateDirectories: false)
      return complete
    }
  }
  #expect(try Data(contentsOf: moved.appendingPathComponent("original")) == data)
}
