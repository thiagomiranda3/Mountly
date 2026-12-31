import CryptoKit
import Foundation
import Network
import Testing

@testable import MountCore

private func upload(_ root: URL, size: Int64?) throws -> Journal {
  var p = Profile()
  p.kind = .s3
  p.name = "Receiver"
  p.bucket = "mountly-test"
  return try Journal(profile: p, path: "sample", size: size, version: "", base: root)
}

@Test func journalWriterAcceptsOnlyCompleteHTTPBodies() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let bytes = Data(repeating: 65, count: (1 << 20) + 71)
  for chunked in [true, false] {
    let journal = try upload(root, size: chunked ? nil : Int64(bytes.count))
    let receiver = try JournalWriter(journal)
    // The entire request is already buffered. The connection is never started.
    let io = HTTP(NWConnection(host: "127.0.0.1", port: 9, using: .tcp))
    let fields: [String: String]
    if chunked {
      fields = ["transfer-encoding": "chunked"]
      for slice in [bytes.prefix(37), bytes.dropFirst(37)] {
        io.buffer.append(Data((String(slice.count, radix: 16) + "\r\n").utf8))
        io.buffer.append(slice)
        io.buffer.append(Data("\r\n".utf8))
      }
      io.buffer.append(Data("0\r\n\r\n".utf8))
    } else {
      fields = ["content-length": String(bytes.count)]
      io.buffer = bytes
    }
    let sentinel = Data("GET ".utf8)
    io.buffer.append(sentinel)
    let digest = try await io.consume(HTTP.Body(fields, upload: true), to: receiver)
    try receiver.finish()
    #expect(io.buffer == sentinel)
    #expect(receiver.count == Int64(bytes.count))
    #expect(try Data(contentsOf: journal.file) == bytes)
    #expect(digest == Data(SHA256.hash(data: bytes)))
    try journal.beginUpload(digest)
    #expect(try PendingUpload(folder: journal.folder).hasVerifiedPayload())
    #expect(throws: Failure.self) { try receiver.write(contentsOf: bytes) }
  }
}

@Test func journalWriterValidatesSizeBeforeAcceptingData() throws {
  #expect(try HTTP.Body([:], upload: false).size == 0)
  #expect(try HTTP.Body(["content-length": "0034"], upload: true).size == 34)
  #expect(try HTTP.Body(["transfer-encoding": "Chunked"], upload: true).size == nil)
  for fields: [String: String] in [
    [:], ["content-range": "bytes 0-2/6", "content-length": "3"],
    ["transfer-encoding": "chunked", "content-length": "0"], ["transfer-encoding": "invalid"],
    ["content-length": "-1"], ["content-length": ""], ["content-length": "+1"],
    ["content-length": "9223372036854775808"],
  ] {
    #expect(throws: Failure.self) { try HTTP.Body(fields, upload: true) }
  }
}

@Test func journalWriterRejectsPartialAndOversizedRequests() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  #expect(throws: Failure.self) { try upload(root, size: -1) }
  #expect(!fm.fileExists(atPath: root.path))
  for size: Int64 in [0, 8] {
    let empty = try upload(root, size: size)
    let writer = try JournalWriter(empty)
    #expect(throws: Failure.self) { try JournalWriter(empty) }
    if size == 0 {
      try writer.finish()
    } else {
      try writer.write(contentsOf: Data([3]))
      #expect(throws: Failure.self) { try writer.finish() }
      #expect(try PendingUpload(folder: empty.folder).state == "receiving")
      #expect(try Data(contentsOf: empty.file) == Data([3]))
    }
    let over = try upload(root, size: size)
    let tooMuch = try JournalWriter(over)
    #expect(throws: Failure.self) {
      try tooMuch.write(contentsOf: Data(repeating: 1, count: Int(size) + 1))
    }
    #expect(throws: Failure.self) { try tooMuch.finish() }
    #expect(try PendingUpload(folder: over.folder).state == "receiving")
    #expect(try Data(contentsOf: over.file).isEmpty)
  }
}

@Test func journalWriterPreservesReplacementBeforeAndDuringStream() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let sentinel = Data("Replacement".utf8)
  for change in ["hardlink", "symlink", "replace", "nonempty", "during"] {
    let journal = try upload(root, size: nil)
    let other = root.appendingPathComponent(UUID().uuidString)
    try sentinel.write(to: other)
    if change == "during" {
      let writer = try JournalWriter(journal)
      try writer.write(contentsOf: Data([1]))
      let moved = root.appendingPathComponent(UUID().uuidString)
      try fm.moveItem(at: journal.file, to: moved)
      try fm.copyItem(at: other, to: journal.file)
      try writer.write(contentsOf: Data([2]))
      #expect(throws: Failure.self) { try writer.finish() }
      #expect(try Data(contentsOf: moved) == Data([1, 2]))
      #expect(try Data(contentsOf: journal.file) == sentinel)
    } else {
      if change == "nonempty" {
        try sentinel.write(to: journal.file)
      } else {
        try fm.removeItem(at: journal.file)
        if change == "hardlink" {
          try fm.linkItem(at: other, to: journal.file)
        } else if change == "symlink" {
          try fm.createSymbolicLink(at: journal.file, withDestinationURL: other)
        } else {
          try Data().write(to: journal.file)
        }
      }
      #expect(throws: Failure.self) { try JournalWriter(journal) }
    }
    #expect(try Data(contentsOf: other) == sentinel)
    #expect(try PendingUpload(folder: journal.folder).state == "receiving")
  }
}

@Test func journalWriterCancellationPreservesPrefix() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let journal = try upload(root, size: 2 << 20)
  let task = Task.detached {
    let writer = try JournalWriter(journal)
    try writer.write(contentsOf: Data([0, 1, 2]))
    withUnsafeCurrentTask { $0?.cancel() }
    try writer.write(contentsOf: Data([3]))
    try writer.finish()
  }
  await #expect(throws: CancellationError.self) { try await task.value }
  #expect(try Data(contentsOf: journal.file) == Data([0, 1, 2]))
  #expect(try PendingUpload(folder: journal.folder).state == "receiving")
}

@Test(arguments: [0, 1, 4095, 4096, 4097, (1 << 20) + 29])
func journalWriterReleasesOnlyUnusedBlocks(_ length: Int) throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let body = Data(repeating: 77, count: length)
  for expected in [Int64(4 << 20), nil] {
    let journal = try upload(root, size: expected)
    let receiver = try JournalWriter(journal)
    let before = try Set(fm.contentsOfDirectory(atPath: journal.folder.path))
    try receiver.write(contentsOf: body)
    var held = stat()
    try #require(stat(journal.file.path, &held) == 0)
    if expected == nil {
      try receiver.finish()
    } else {
      #expect(throws: Failure.self) { try receiver.finish() }
    }
    receiver.close()
    let read = try FileHandle(forReadingFrom: journal.file)
    defer { try? read.close() }
    var stored = stat()
    try #require(fstat(read.fileDescriptor, &stored) == 0)
    #expect(CopyNode(stored) == CopyNode(held))
    let preserved = try read.readToEnd() ?? Data()
    #expect(preserved == body)
    #expect(try Set(fm.contentsOfDirectory(atPath: journal.folder.path)) == before)
    if StagingSpace.localAPFS(read.fileDescriptor) {
      #expect(stored.st_blocks * 512 <= Int64(length + 64 * 1024))
    }
  }
}

@Test func journalWriterNeverTrimsBytesAppendedAfterInterruption() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let journal = try upload(root, size: 4 << 20)
  let receiver = try JournalWriter(journal)
  let first = Data([42])
  let other = Data(repeating: 7, count: 65537)
  try receiver.write(contentsOf: first)
  let writer = try FileHandle(forWritingTo: journal.file)
  try writer.seekToEnd()
  try writer.write(contentsOf: other)
  try writer.close()
  receiver.close()
  #expect(try Data(contentsOf: journal.file) == first + other)
  #expect(try PendingUpload(folder: journal.folder).state == "receiving")
}
