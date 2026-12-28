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
