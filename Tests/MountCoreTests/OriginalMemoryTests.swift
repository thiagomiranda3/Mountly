import CryptoKit
import Foundation
import Testing

@testable import MountCore

/// Run alone: physical footprint and peak RSS belong to the whole process.
/// An outer autorelease pool models one synchronous pass over a file. The
/// check must not depend on returning to the run loop between every read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ORIGINAL_MIB"] != nil))
func boundedOriginalMemory() throws {
  let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: folder) }
  let raw = folder.appending(path: "raw")
  let saved = EditSession.savedFile(folder, "movie.bin")
  let mib = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_ORIGINAL_MIB"].flatMap(Int.init))
  try #require((64...1024).contains(mib))
  let size = Int64(mib << 20) + 131
  let hash = try autoreleasepool {
    try Data().write(to: raw)
    let file = try FileHandle(forWritingTo: raw)
    defer { try? file.close() }
    var block = Data(repeating: 0xd7, count: 1 << 20)
    var hash = SHA256()
    for index in 0..<mib {
      // An omitted or duplicated extent must change the independent digest.
      withUnsafeBytes(of: UInt64(index).littleEndian) { block.replaceSubrange(0..<8, with: $0) }
      try file.write(contentsOf: block)
      hash.update(data: block)
    }
    try file.write(contentsOf: block.prefix(131))
    hash.update(data: block.prefix(131))
    return Data(hash.finalize())
  }
  func measure(_ name: String, _ read: () throws -> Void) throws {
    try autoreleasepool {
      let start = ContinuousClock.now
      let before = try ProcessSample()
      try read()
      let after = try ProcessSample()
      let footprint = Int64(after.memory) - Int64(before.memory)
      let peak = after.peak - before.peak
      print(
        "ORIGINAL_MEMORY", name, "size", size, "elapsed", start.duration(to: .now), "cpu_us",
        after.cpu - before.cpu, "footprint_delta", footprint, "peak_rss_delta", peak)
      #expect(footprint < 32 << 20)
      #expect(peak < 32 << 20)
    }
  }
  try measure("install") {
    try OriginalIntegrity.install(raw, as: saved, size: size, expected: hash)
  }
  try measure("digest") {
    let actual = try OriginalIntegrity.digest(saved, size: size, sealed: true)
    #expect(actual == hash)
  }
  var profile = Profile()
  profile.kind = .s3
  let journal = try Journal(
    profile: profile, path: "movie.bin", size: size, version: "",
    base: folder.appending(path: "journals"))
  try measure("journal") {
    let input = try FileHandle(forReadingFrom: saved)
    defer { try? input.close() }
    let writer = try JournalWriter(journal)
    while let part = try input.readChunk(upToCount: 1 << 20), !part.isEmpty {
      try writer.write(contentsOf: part)
    }
    try writer.finish()
    #expect(try fileDigest(journal.file) == hash)
  }
  try measure("sectors") {
    let input = try FileHandle(forReadingFrom: saved)
    defer { try? input.close() }
    var digest = SHA256()
    var offset = 0
    while offset < size {
      let count = min(1 << 20, Int(size) - offset)
      let data = try OriginalIntegrity.read(
        input, url: saved, size: size, offset: offset, count: count, sealed: true)
      guard data.count == count else { throw Failure("Incomplete read") }
      digest.update(data: data)
      offset += count
    }
    #expect(Data(digest.finalize()) == hash)
  }
}
