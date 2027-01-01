import Foundation
import Testing

@testable import MountCore

enum AttributeFixture {
  static func samples(forkSize: Int) throws -> [(String, Data)] {
    [
      ("com.apple.metadata:_kMDItemUserTags", try PropertyListEncoder().encode(["Mountly\n4"])),
      ("com.apple.ResourceFork", Data(repeating: 84, count: forkSize)),
      ("org.mountly.example", Data([7, 42, 5])),
    ]
  }

  static func attach(_ url: URL, forkSize: Int = 70_001) throws {
    for (key, data) in try samples(forkSize: forkSize) {
      let result = data.withUnsafeBytes {
        setxattr(url.path, key, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW)
      }
      try #require(result == 0, "setxattr \(key) errno \(errno)")
    }
  }

  static func verify(_ url: URL, forkSize: Int = 70_001) throws {
    let result = try MacMetadata.inspect(url)
    #expect(result.contains([.tags, .resourceFork, .attributes]))
    for (key, data) in try samples(forkSize: forkSize) {
      var read = Data(count: data.count)
      let count = read.withUnsafeMutableBytes {
        getxattr(url.path, key, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
      }
      try #require(count == data.count, "getxattr \(key) errno \(errno)")
      #expect(read == data)
    }
  }
}

@Test func localMacMetadata() throws {
  let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: file) }
  try Data("bytes".utf8).write(to: file, options: .withoutOverwriting)
  try AttributeFixture.attach(file)
  try AttributeFixture.verify(file)
  #expect(try Data(contentsOf: file) == Data("bytes".utf8))
}

@Test func signaturesCoverSameSizeChangesAndLargeForks() throws {
  let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: file) }
  try Data("same payload".utf8).write(to: file, options: .withoutOverwriting)
  try AttributeFixture.attach(file)
  let bytes = try fileDigest(file)
  let before = try MacMetadata.signature(file)
  let attr = "org.mountly.example"
  let changed = Data([7, 42, 4])
  try #require(
    changed.withUnsafeBytes {
      setxattr(file.path, attr, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    } == 0)
  #expect(try MacMetadata.signature(file) != before)
  var fork = Data(repeating: 4, count: (2 << 20) + 41)
  func update(_ data: Data) throws -> Data {
    try #require(
      data.withUnsafeBytes {
        setxattr(file.path, "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
      } == 0)
    return try MacMetadata.signature(file)
  }
  let large = try update(fork)
  fork[fork.count - 2] = 3
  #expect(try update(fork) != large)
  #expect(try fileDigest(file) == bytes)
}

@Test func expandedAttributeProofBindsOnlyTheActualAddedQuarantine() throws {
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let values = ["plain", "first", "next", "different"].map { root.appending(path: $0) }
  for (index, file) in values.enumerated() {
    try Data("test".utf8).write(to: file, options: .withoutOverwriting)
    try AttributeFixture.attach(file, forkSize: (1 << 20) + 17)
    if index > 0 {
      let stamp = Data((index == 2 ? "0081;657090ab;Fixture;" : "0081;657090aa;Fixture;").utf8)
      let rc = stamp.withUnsafeBytes {
        setxattr(
          file.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0,
          XATTR_NOFOLLOW | XATTR_CREATE)
      }
      try #require(rc == 0)
    }
    if index == 3 {
      try #require(setxattr(file.path, "z.extra", "x", 1, 0, XATTR_CREATE | XATTR_NOFOLLOW) == 0)
    }
  }
  let original = try MacMetadata.signature(values[0])
  let receipt = try MacMetadata.verifiedSignature(from: values[0], to: values[1])
  #expect(receipt != original)
  #expect(try MacMetadata.signature(values[1]) == receipt)
  #expect(try MacMetadata.signature(values[1], allowingAddedQuarantine: true) == original)
  #expect(try MacMetadata.verifiedSignature(from: values[0], to: values[2]) != receipt)
  #expect(throws: Failure.self) {
    try MacMetadata.verifiedSignature(from: values[1], to: values[0])
  }
  #expect(throws: Failure.self) {
    try MacMetadata.verifiedSignature(from: values[1], to: values[2])
  }
  #expect(throws: Failure.self) {
    try MacMetadata.verifiedSignature(from: values[0], to: values[3])
  }
}

@Test func convertedHiddenRecordsAllowOnlyTheSingleInvisibleBitAndQuarantine() throws {
  let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try Data().write(to: file, options: .withoutOverwriting)
  defer { try? FileManager.default.removeItem(at: file) }
  let empty = try MacMetadata.signature(file)
  #expect(try MacMetadata.convertedSidecar(file, hidden: false) == empty)
  #expect(throws: Failure.self) { try MacMetadata.convertedSidecar(file, hidden: true) }
  func set(_ name: String, _ value: Data) throws {
    let rc = value.withUnsafeBytes {
      setxattr(file.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    try #require(rc == 0)
  }
  var record = Data(repeating: 0, count: 32)
  record[8] = 0x40
  try set("com.apple.FinderInfo", record)
  let hidden = try MacMetadata.convertedSidecar(file, hidden: true)
  #expect(try MacMetadata.signature(file) == hidden)
  #expect(throws: Failure.self) { try MacMetadata.convertedSidecar(file, hidden: false) }
  try set("com.apple.quarantine", Data("0081;657090ab;Fixture;".utf8))
  let sealed = try MacMetadata.convertedSidecar(file, hidden: true)
  #expect(sealed != hidden)
  #expect(try MacMetadata.signature(file) == sealed)
  record[9] = 2
  try set("com.apple.FinderInfo", record)
  #expect(throws: Failure.self) { try MacMetadata.convertedSidecar(file, hidden: true) }
  record[9] = 0
  try set("com.apple.FinderInfo", record)
  try set("org.mountly.unexpected", Data([1]))
  #expect(throws: Failure.self) { try MacMetadata.convertedSidecar(file, hidden: true) }
}
