import Foundation
import Testing

@testable import MountCore

@Test func diskStateIntegrity() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let content = ["note": "test-before"]
  for name in ["base.plist", "versions.plist", "drafts.plist", "mount-point.plist"] {
    let target = root.appendingPathComponent(name)
    try writeState(content, to: target)
    #expect(try DiskState.read([String: String].self, from: target) == content)
    try DiskState.write(content, to: target)
    let raw = try Data(contentsOf: target)
    #expect(try PropertyListDecoder().decode([String: String].self, from: raw) == content)
    let start = try #require(raw.range(of: Data("test-before".utf8))?.lowerBound)
    let file = try FileHandle(forUpdating: target)
    try file.seek(toOffset: UInt64(start))
    try file.write(contentsOf: Data("b".utf8))
    try file.close()
    let corrupt = try Data(contentsOf: target)
    #expect(
      try PropertyListDecoder().decode([String: String].self, from: corrupt)["note"]
        == "best-before")
    #expect(throws: Failure.self) { try DiskState.read([String: String].self, from: target) }
    #expect(try Data(contentsOf: target) == corrupt)
    try DiskState.write(content, to: target)
    let moved = root.appendingPathComponent("other")
    try fm.moveItem(at: target, to: moved)
    #expect(throws: Failure.self) { try DiskState.read([String: String].self, from: moved) }
    try fm.moveItem(at: moved, to: target)
    #expect(try DiskState.read([String: String].self, from: target) == content)
    let short = try FileHandle(forUpdating: target)
    try short.truncate(atOffset: UInt64(raw.count - 1))
    try short.close()
    #expect(throws: Failure.self) { try DiskState.read([String: String].self, from: target) }
  }
}

@Test func originalBlocks() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let chunk = OriginalIntegrity.blockSize
  for length in [7, chunk, chunk + 1, 3 * chunk + 31] {
    let path = "file-\(length)"
    let temp = root.appendingPathComponent("temp")
    let dest = EditSession.savedFile(root, path)
    let content = Data(repeating: 42, count: length)
    try content.write(to: temp)
    let size = Int64(length)
    let hash = try fileDigest(temp)
    #expect(throws: Failure.self) {
      try OriginalIntegrity.install(temp, as: dest, size: size, expected: Data(count: 32))
    }
    #expect(!fm.fileExists(atPath: dest.path))
    try OriginalIntegrity.install(temp, as: dest, size: size, expected: hash)
    func read(_ offset: Int, _ count: Int) throws -> Data? {
      try EditSession.original(
        in: root, path: path, size: size, offset: offset, count: count, sealed: true)
    }
    #expect(try read(1, length - 1) == content.dropFirst())
    #expect(try OriginalIntegrity.digest(dest, size: size, sealed: true) == hash)
    let file = try FileHandle(forUpdating: dest)
    try file.seek(toOffset: UInt64(length - 1))
    try file.write(contentsOf: Data([1]))
    #expect(throws: Failure.self) { try read(length - 1, 1) }
    #expect(throws: Failure.self) { try OriginalIntegrity.digest(dest, size: size, sealed: true) }
    if length > chunk {
      #expect(try read(0, 1) == Data([42]))
      try fm.removeItem(at: dest.appendingPathExtension("blocks"))
      #expect(throws: Failure.self) { try read(0, 1) }
    }
    try file.truncate(atOffset: UInt64(length - 1))
    try file.close()
    #expect(throws: Failure.self) { try read(0, 1) }
  }
}

@Test func missingOriginalProof() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let url = EditSession.savedFile(root, "note")
  let bytes = Data("legacy".utf8)
  try bytes.write(to: url)
  #expect(
    try EditSession.original(in: root, path: "note", size: 6, offset: 1, count: 2, sealed: false)
      == Data("eg".utf8))
  #expect(throws: Failure.self) {
    try EditSession.original(in: root, path: "note", size: 6, offset: 1, count: 2, sealed: true)
  }
  #expect(throws: Failure.self) { try OriginalIntegrity.digest(url, size: 6, sealed: true) }
  #expect(try Data(contentsOf: url) == bytes)
}

@Test func shadowIntegrity() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let url = root.appendingPathComponent("writes.shadow")
  #expect(try ShadowIntegrity.verify(url, against: nil) == nil)
  var bytes = Data(repeating: 35, count: (2 << 20) + 31)
  try bytes.write(to: url)
  let id = try #require(try ShadowIntegrity.identity(url))
  let proof = try ShadowIntegrity.capture(url, id)
  #expect(try ShadowIntegrity.verify(url, against: proof) == id)
  bytes[1 << 20] ^= 1
  try bytes.write(to: url, options: .atomic)
  #expect(throws: Failure.self) { try ShadowIntegrity.capture(url, id) }
  #expect(throws: Failure.self) { try ShadowIntegrity.verify(url, against: proof) }
  #expect(try Data(contentsOf: url) == bytes)
  try bytes.dropLast().write(to: url)
  #expect(throws: Failure.self) { try ShadowIntegrity.verify(url, against: proof) }
  let other = root.appendingPathComponent("other")
  try fm.moveItem(at: url, to: other)
  #expect(throws: Failure.self) { try ShadowIntegrity.verify(url, against: proof) }
  try fm.createSymbolicLink(at: url, withDestinationURL: other)
  #expect(throws: Failure.self) { try ShadowIntegrity.verify(url, against: .writing) }
  try fm.removeItem(at: url)
  try fm.linkItem(at: other, to: url)
  #expect(throws: Failure.self) { try ShadowIntegrity.verify(url, against: nil) }
}

@Test func liveShadowRejectsReplacementAndTruncation() throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let fm = FileManager.default
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let url = root.appendingPathComponent("shadow")
  let original = Data(repeating: 1, count: 4096)
  try original.write(to: url)
  var live = LiveShadow(try #require(try ShadowIntegrity.identity(url)))
  let file = try FileHandle(forWritingTo: url)
  defer { try? file.close() }
  try file.truncate(atOffset: 8192)
  try live.check(url)
  var replaced = live
  try file.truncate(atOffset: 4096)
  #expect(throws: Failure.self) { try live.check(url) }
  try file.truncate(atOffset: 8192)
  #expect(throws: Failure.self) { try live.check(url) }
  try Data(repeating: 1, count: 8192).write(to: url, options: .atomic)
  #expect(throws: Failure.self) { try replaced.check(url) }
}
