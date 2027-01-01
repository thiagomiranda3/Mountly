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

#if DEBUG
  @Test func macAttributeProofRejectsAMovedSameLengthValue() throws {
    let root = URL.temporaryDirectory.appending(
      component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let item = root.appending(component: "Proof.txt")
    let copy = root.appending(component: "Copy.txt")
    let text = Data("original document".utf8)
    try text.write(to: item, options: .withoutOverwriting)
    try text.write(to: copy, options: .withoutOverwriting)
    let name = "org.mountly.editor-revision"
    let original = Data("Outro arquivo + 2\n".utf8)
    let changed = Data(repeating: 0, count: original.count)
    @Sendable func stamp(_ url: URL, _ value: Data) throws {
      let result = value.withUnsafeBytes {
        setxattr(url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
      }
      guard result == 0 else { throw POSIXError(.EIO) }
    }
    let empty = try MacMetadata.inspect(item)
    try #require(empty.isEmpty)
    #expect(try empty.proof(item) == nil)
    let add: @Sendable (String?) throws -> Void = { name in
      if name == nil { try stamp(item, original) }
    }
    MacMetadata.$afterAttributeValue.withValue(add) {
      #expect(throws: Failure.self) { try MacMetadata.signature(item) }
    }
    #expect(throws: Failure.self) { try empty.proof(item) }
    try stamp(copy, original)
    let handle = try FileHandle(forReadingFrom: item)
    defer { try? handle.close() }
    try stamp(item, original)
    let expected = try MacMetadata.signature(item)
    let replace: @Sendable (String?) throws -> Void = { key in
      if key == name { try stamp(item, changed) }
    }
    for mode in 0..<3 {
      try stamp(item, original)
      try MacMetadata.$afterAttributeValue.withValue(replace) {
        // Directory inspection should not fetch or change a value.
        let types = try MacMetadata.inspect(item)
        #expect(types.contains(.attributes))
        #expect(throws: Failure.self) {
          switch mode {
          case 0: _ = try MacMetadata.signature(item)
          case 1: _ = try MacMetadata.signature(descriptor: handle.fileDescriptor)
          default: try MacMetadata.verifyCopy(from: item, to: copy)
          }
        }
      }
      #expect(try MacMetadata.signature(item) != expected)
      #expect(try MacMetadata.signature(copy) == expected)
      #expect(try Data(contentsOf: item) == text)
      #expect(try Data(contentsOf: copy) == text)
    }
    try stamp(item, original)
    try MacMetadata.verifyCopy(from: item, to: copy)
  }
#endif

@Test(arguments: [1, 18, 1024, 1025, 65536])
func macAttributeConfirmationIsExact(length: Int) throws {
  var bytes = Data(repeating: 0x42, count: length)
  let result = try bytes.withUnsafeMutableBytes { buffer in
    #expect(MacAttributeValue.confirm(buffer) { $0.count })
    #expect(!MacAttributeValue.confirm(buffer) { $0.count - 1 })
    #expect(!MacAttributeValue.confirm(buffer) { _ in -1 })
    #expect(
      !MacAttributeValue.confirm(buffer) { other in
        other[other.count - 1] ^= 1
        return other.count
      })
    try #require(throws: CancellationError.self) {
      try MacAttributeValue.confirm(buffer) { _ in throw CancellationError() }
    }
    return buffer[length - 1]
  }
  #expect(result == 0x43)
}

@Test func macAttributeNamesUseOneCallForSmallListsAndBoundTheFallback() throws {
  var sizes = [Int]()
  func read(_ bytes: [UInt8], truncate: Bool = false) -> [String]? {
    sizes = []
    return MacAttributeValue.names { pointer, size in
      sizes.append(size)
      guard let pointer else { return bytes.count }
      guard size >= bytes.count else {
        errno = ERANGE
        return -1
      }
      for i in bytes.indices { pointer[i] = CChar(bitPattern: bytes[i]) }
      return bytes.count - (truncate ? 1 : 0)
    }
  }
  #expect(read([]) == [])
  #expect(sizes == [1024])
  #expect(read(Array("café\0name\0".utf8)) == ["café", "name"])
  #expect(sizes == [1024])
  let names = (0..<64).map { "org.name.number" + String(format: "%04d", $0) }
  let large = Array((names.joined(separator: "\0") + "\0").utf8)
  #expect(read(large) == names)
  #expect(sizes == [1024, 0, large.count])
  #expect(read(large, truncate: true) == nil)
  #expect(read([0]) == nil)
  #expect(read([1, 0, 0]) == nil)
  #expect(read([1, 2]) == nil)
  #expect(read([0xFF, 0]) == nil)
  for result in [8, (1 << 20) + 1] {
    let rejected = MacAttributeValue.names { _, size in
      if size == 0 { return result }
      errno = ERANGE
      return -1
    }
    #expect(rejected == nil)
  }
  let failed = MacAttributeValue.names { _, _ in
    errno = EIO
    return -1
  }
  #expect(failed == nil)
}

@Test func macAttributeNamesIncludeRealListsLargerThanTheStackBuffer() throws {
  let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
  try Data("sample".utf8).write(to: url, options: .withoutOverwriting)
  defer { try? FileManager.default.removeItem(at: url) }
  let handle = try FileHandle(forReadingFrom: url)
  defer { try? handle.close() }
  let names = (0..<16).map { "org.mountly.names." + String($0) + String(repeating: "n", count: 77) }
  for (index, key) in names.enumerated() {
    var byte = UInt8(index)
    let status = setxattr(url.path, key, &byte, 1, 0, XATTR_CREATE | XATTR_NOFOLLOW)
    try #require(status == 0)
  }
  try #require(listxattr(url.path, nil, 0, XATTR_NOFOLLOW) > 1024)
  let result = try #require(
    MacAttributeValue.names {
      flistxattr(handle.fileDescriptor, $0, $1, 0)
    })
  #expect(Set(names).isSubset(of: Set(result)))
  let byPath = try MacMetadata.signature(url)
  #expect(try MacMetadata.signature(descriptor: handle.fileDescriptor) == byPath)
  let last = try #require(names.last)
  try #require(removexattr(url.path, last, XATTR_NOFOLLOW) == 0)
  #expect(try MacMetadata.signature(url) != byPath)
}
