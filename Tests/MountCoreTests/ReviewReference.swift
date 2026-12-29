import CryptoKit
import Foundation
import Testing

@testable import MountCore

private typealias Reference = EditSession.ReviewReference
private func sum(_ bytes: Data) -> String {
  SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private func parseList(_ data: Data, paths: Set<String>, chunk: Int = 4096) throws -> [String: Data]
{
  var parser = Reference.Manifest(paths: paths)
  for index in stride(from: 0, to: data.count, by: chunk) {
    try data[index..<min(index + chunk, data.count)].withUnsafeBytes { try parser.feed($0) }
  }
  return try parser.finish()
}

@Test func reviewReferenceSHA256() throws {
  let data = Data("abc".utf8)
  let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  #expect(Reference.validChecksum(" \t\(hash)\n"))
  #expect(try Reference.hash(hash.uppercased()) == Data(SHA256.hash(data: data)))
  for invalid in [
    "", "𝟬" + String(hash.dropFirst()), hash + "0", String(hash.dropLast()),
    String(hash.dropLast()) + "g", "sha256:" + hash, hash + " *foo",
  ] {
    #expect(!Reference.validChecksum(invalid))
  }
}

@Test func reviewReferenceList() throws {
  let a = Data("🦊".utf8)
  let b = Data()
  let path = "fotos/Ação # 17 😃.jpg"
  let next = " arquivo "
  let digest = sum(a)
  let list = Data(
    ("\u{feff}" + digest.uppercased() + " *./" + path.decomposedStringWithCanonicalMapping
      + "\r\n\n" + sum(b) + "  " + next + "\n" + digest + "  unused").utf8)
  let expected = [path: Data(SHA256.hash(data: a)), next: Data(SHA256.hash(data: b))]
  for n in [1, 2, 3, 17, 64, 65, 66, 67, 4096] {
    #expect(try parseList(list, paths: [path, next], chunk: n) == expected)
  }
  #expect(throws: Failure.self) { try parseList(list, paths: ["arquivo"]) }
  let row = digest + "  ok"
  for bad in [
    "", row + "\n" + digest + " *./ok", digest + "  ", digest + "# ok", digest + " *",
    String(digest.dropFirst()) + "  ok", "⚠️",
  ] {
    #expect(throws: Failure.self) { try parseList(Data(bad.utf8), paths: ["ok"]) }
  }
  for bad in [
    "/x", "././x", "../x", "/", "x/", "a/../x", "a//b", "x\\b", "x/.\u{0}", "x\tb", "./../t",
    "x\ry", "/../\u{0301}b", "a/../\u{0301}foo", String(repeating: "b", count: 256),
  ] {
    let malformed = Data((row + "\n" + digest + "  " + bad).utf8)
    #expect(throws: Failure.self) { try parseList(malformed, paths: ["ok"]) }
  }
  let invalidUTF8 = Data((row + "\n" + digest + "  a").utf8) + Data([0xff])
  #expect(throws: Failure.self) { try parseList(invalidUTF8, paths: ["ok"]) }
  #expect(throws: Failure.self) {
    try parseList(Data(repeating: 32, count: 4201), paths: ["ok"], chunk: 103)
  }
}

@Test func reviewReferenceRead() async throws {
  let fm = FileManager.default
  let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: temp, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: temp) }
  let folder = temp.appendingPathComponent("One")
  try fm.createDirectory(at: folder, withIntermediateDirectories: false)
  let file = folder.appendingPathComponent("ação # ?.txt")
  let data = Data(repeating: 55, count: (2 << 20) + 37)
  try data.write(to: file)
  let local = try Reference.localPath(file, folder: false)
  let base = try Reference.localPath(temp, folder: true)
  var info = stat()
  try #require(lstat(local.path, &info) == 0)
  var chunkLengths = [Int]()
  var hash = SHA256()
  try Reference.read(local, excluding: -1, bytes: Int64(data.count)) {
    chunkLengths.append($0.count)
    hash.update(bufferPointer: $0)
  }
  #expect(chunkLengths.count >= 3 && chunkLengths.allSatisfy { $0 <= 1 << 20 })
  #expect(hash.finalize() == SHA256.hash(data: data))
  #expect(throws: Failure.self) { try Reference.read(local, excluding: info.st_dev) { _ in } }
  #expect(throws: Failure.self) { try Reference.read(local, excluding: -1, bytes: 0) { _ in } }
  #expect(throws: Failure.self) { try Reference.read(base, excluding: -1) { _ in } }
  let link = base.appendingPathComponent("Other")
  try fm.createSymbolicLink(at: link, withDestinationURL: folder)
  #expect(throws: Failure.self) { try Reference.localPath(link, folder: true) }
  #expect(throws: Failure.self) {
    try Reference.read(link.appendingPathComponent(file.lastPathComponent), excluding: -1) { _ in }
  }
  let alias = base.appendingPathComponent("alias")
  try fm.createSymbolicLink(at: alias, withDestinationURL: file)
  #expect(throws: Failure.self) { try Reference.localPath(alias, folder: false) }
  #expect(throws: Failure.self) { try Reference.read(alias, excluding: -1) { _ in } }
  #expect(throws: Failure.self) {
    var replaced = false
    try Reference.read(local, excluding: -1, bytes: Int64(data.count)) { _ in
      if !replaced {
        try data.write(to: file, options: .atomic)
        replaced = true
      }
    }
  }
  let task = Task {
    try Reference.read(local, excluding: -1) { _ in
      withUnsafeCurrentTask { $0?.cancel() }
    }
  }
  await #expect(throws: CancellationError.self) { try await task.value }
  let f = try FileHandle(forWritingTo: file)
  try f.truncate(atOffset: (64 << 20) + 1)
  try f.close()
  #expect(throws: Failure.self) {
    try Reference.read(local, excluding: -1) { _ in Issue.record("Read an oversized list") }
  }
}

func verifyReviewReference(
  _ session: EditSession, changes: [EditSession.Change], disk: URL, local: URL
) async throws -> EditSession.Change {
  let only = try #require(changes.first { $0.path == "offline.txt" })
  let both = try await session.review(only: "changed.txt", metadataOnly: true) + [only]
  try #require(both.count == 2)
  let fm = FileManager.default
  let tree = local.appendingPathComponent("Originals")
  try fm.createDirectory(at: tree, withIntermediateDirectories: false)
  let listing = tree.appendingPathComponent("checksums.sha256")
  let file = tree.appendingPathComponent("offline.txt")
  let valid = Data("offline".utf8)
  let other = Data("local version".utf8)
  let bad = Data("offl1ne".utf8)
  try other.write(to: tree.appendingPathComponent("changed.txt"))
  try bad.write(to: file)
  try Data((sum(bad) + "  ./offline.txt\r\n" + sum(other) + " *changed.txt").utf8).write(
    to: listing)
  for ref: Reference in [
    .file(file), .folder(tree), .checksum(sum(bad)), .manifest(listing),
    .file(disk.appendingPathComponent("offline.txt")), .folder(disk),
  ] {
    await #expect(throws: Failure.self) { try await session.bindForReview(changes, against: ref) }
  }
  for ref: Reference in [.folder(tree), .manifest(listing), .file(file), .checksum(sum(valid))] {
    await #expect(throws: Failure.self) { try await session.bindForReview(both, against: ref) }
  }
  await #expect(throws: Failure.self) {
    try await session.bindForReview([only, only], against: .folder(tree))
  }
  try valid.write(to: file)
  try Data((sum(valid) + "  ./offline.txt\n" + sum(other) + " *changed.txt").utf8).write(
    to: listing)
  for ref: Reference in [.folder(tree), .manifest(listing)] {
    let confirmed = try await session.bindForReview(both, against: ref)
    #expect(confirmed.map(\.path) == both.map(\.path))
    #expect(
      confirmed.map(\.reviewedContent) == [
        Data(SHA256.hash(data: other)), Data(SHA256.hash(data: valid)),
      ])
  }
  let checked = try await session.bindForReview(
    changes, against: .checksum(" " + sum(valid).uppercased() + "\n"))
  #expect(checked.first?.reviewedContent == Data(SHA256.hash(data: valid)))
  let fromFile = try await session.bindForReview(changes, against: .file(file))
  return try #require(fromFile.first)
}
