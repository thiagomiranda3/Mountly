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
