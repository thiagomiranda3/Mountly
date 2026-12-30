import CryptoKit
import Foundation
import Testing

@testable import MountCore

private struct Fixture {
  let folder: URL
  let archive: URL
  let input: URL
  let original: URL
  var blocks: URL { original.appendingPathExtension("blocks") }
  let data: Data
  let digest: Data

  init(size: Int = OriginalIntegrity.blockSize + 7) throws {
    folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    archive = folder.appending(path: "Originals")
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    input = folder.appending(path: "temporary")
    original = EditSession.savedFile(archive, "sample")
    data = Data(repeating: 19, count: size)
    digest = Data(SHA256.hash(data: data))
    try data.write(to: input)
  }
  func install() throws {
    try OriginalIntegrity.install(input, as: original, size: Int64(data.count), expected: digest)
  }
  func clean() { try? FileManager.default.removeItem(at: folder) }
}

@Test func originalInstallationLeavesAnotherBlockTableIntact() throws {
  let f = try Fixture()
  defer { f.clean() }
  let foreign = Data(repeating: 71, count: 64)
  try foreign.write(to: f.blocks)
  let stamp = try CopyStamp(at: f.blocks.path)
  #expect(throws: (any Error).self) { try f.install() }
  #expect(try CopyStamp(at: f.blocks.path) == stamp)
  #expect(try Data(contentsOf: f.blocks) == foreign)
  #expect(!FileManager.default.fileExists(atPath: f.original.path))
}

@Test func originalInstallationReusesOnlyIdenticalInterruptedMetadata() throws {
  let f = try Fixture()
  defer { f.clean() }
  try f.install()
  let prior = try CopyStamp(at: f.blocks.path)
  try FileManager.default.removeItem(at: f.original)
  try f.data.write(to: f.input)
  try f.install()
  #expect(try CopyStamp(at: f.blocks.path) == prior)
  #expect(
    try OriginalIntegrity.digest(f.original, size: Int64(f.data.count), sealed: true) == f.digest)
}

@Test(arguments: ["file", "table", "alias", "short"])
func originalInstallationRejectsUnrelatedLinksAndLengths(_ failure: String) throws {
  let f = try Fixture()
  defer { f.clean() }
  let fm = FileManager.default
  let other = f.folder.appending(path: "Other")
  try Data(repeating: 21, count: 64).write(to: other)
  switch failure {
  case "file": try fm.createSymbolicLink(at: f.original, withDestinationURL: other)
  case "table": try fm.createSymbolicLink(at: f.blocks, withDestinationURL: other)
  case "alias": try fm.linkItem(at: other, to: f.blocks)
  default: try Data([1]).write(to: f.blocks)
  }
  let before = try fm.contentsOfDirectory(atPath: f.archive.path).sorted()
  #expect(throws: (any Error).self) { try f.install() }
  #expect(try fm.contentsOfDirectory(atPath: f.archive.path).sorted() == before)
  #expect(try Data(contentsOf: other) == Data(repeating: 21, count: 64))
  #expect(try Data(contentsOf: f.input) == f.data)
}

#if DEBUG
  @Test(arguments: ["input", "inputInPlace", "original", "blocks", "folder", "cancel"])
  func originalInstallationChecksPathsAgainAfterReading(_ failure: String) throws {
    let f = try Fixture()
    defer { f.clean() }
    let fm = FileManager.default
    let substitute = Data(repeating: 62, count: f.data.count)
    let moved = f.folder.appending(path: "moved")
    OriginalIntegrity.$beforeInstall.withValue({
      switch failure {
      case "input":
        try substitute.write(to: f.input, options: .atomic)
      case "inputInPlace":
        let file = try FileHandle(forWritingTo: f.input)
        defer { try? file.close() }
        try file.write(contentsOf: substitute)
      case "original": try substitute.write(to: f.original)
      case "blocks": try substitute.write(to: f.blocks)
      case "folder":
        let fm = FileManager.default
        try fm.moveItem(at: f.archive, to: moved)
        try fm.createDirectory(at: f.archive, withIntermediateDirectories: false)
      default: throw CancellationError()
      }
    }) {
      #expect(throws: (any Error).self) { try f.install() }
    }
    if failure == "original" {
      #expect(try Data(contentsOf: f.original) == substitute)
    } else {
      #expect(!fm.fileExists(atPath: f.original.path))
    }
    if failure == "blocks" {
      #expect(try Data(contentsOf: f.blocks) == substitute)
    } else {
      #expect(!fm.fileExists(atPath: f.blocks.path))
    }
    #expect(try Data(contentsOf: f.input) == (failure.hasPrefix("input") ? substitute : f.data))
  }
#endif

@Test func originalInstallationRefusesAnArchiveReachedThroughALink() throws {
  let f = try Fixture()
  defer { f.clean() }
  let fm = FileManager.default
  let other = f.folder.appending(path: "Other")
  try fm.moveItem(at: f.archive, to: other)
  try fm.createSymbolicLink(at: f.archive, withDestinationURL: other)
  #expect(throws: (any Error).self) { try f.install() }
  #expect(try fm.contentsOfDirectory(atPath: other.path).isEmpty)
  #expect(try Data(contentsOf: f.input) == f.data)
  // A folder explicitly chosen in a Finder save dialog can still use an alias.
  let chosen = try SelectedDirectory(f.archive)
  try chosen.validate()
  #expect(try SelectedDirectory(other).node == chosen.node)
}

#if DEBUG
  @Test func originalInstallationLosingARaceKeepsTheWinningPair() throws {
    let f = try Fixture()
    defer { f.clean() }
    let second = f.folder.appending(path: "second")
    let different = Data(repeating: 0x88, count: f.data.count)
    let hash = Data(SHA256.hash(data: different))
    try different.write(to: second)
    OriginalIntegrity.$beforeInstall.withValue({
      // The second installer wins after the first computed its block hashes.
      try OriginalIntegrity.$beforeInstall.withValue(nil) {
        try OriginalIntegrity.install(
          second, as: f.original, size: Int64(different.count), expected: hash)
      }
    }) {
      #expect(throws: (any Error).self) { try f.install() }
    }
    let contents = try EditSession.original(
      in: f.archive, path: "sample", size: Int64(different.count),
      offset: 0, count: different.count, sealed: true)
    #expect(contents == different)
    #expect(try Data(contentsOf: f.input) == f.data)
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.archive.path).count == 2)
  }
#endif
