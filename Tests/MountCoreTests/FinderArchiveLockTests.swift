import Foundation
import Testing

@testable import MountCore

@Test func interruptedArchiveReadNeverCountsAsDelivered() throws {
  let entry = Entry(name: "Document", size: 4, etag: "tag")
  let path = "Folder/" + entry.name
  func file(_ item: Entry, session: UInt64 = 42) -> FinderLocks.File {
    FinderLocks.File(
      path: path, entry: item, digest: Data(repeating: 7, count: 32),
      session: session, initial: false, origin: .written, extractedAt: .now)
  }
  let storage = FinderVersions(editing: true)
  var read = try #require(storage.beginRead(path, entry, range: 0..<4, session: 42))
  read.received(Data([1, 2]))
  #expect(!storage.interrupted(path, file: file(entry)))
  storage.endRead(read, success: false)
  #expect(storage.interrupted(path, file: file(entry)))
  #expect(!storage.interrupted("Document", file: file(entry)))
  #expect(!storage.interrupted(path, file: file(entry, session: 43)))
  #expect(!storage.interrupted(path, file: file(Entry(name: entry.name, size: 4, etag: "peer"))))
  #expect(throws: Failure.self) { try storage.reviewed(path, entry: entry, session: 42) }
  #expect(throws: Failure.self) { try storage.take(path, ifMatch: nil, session: 42) }
  var next = try #require(storage.beginRead(path, entry, range: 0..<4, session: 42))
  next.received(Data([1, 2, 3, 4]))
  storage.endRead(next, success: true)
  #expect(!storage.interrupted(path, file: file(entry)))
  #expect(try storage.reviewed(path, entry: entry, session: 42) != nil)
}

@Test(arguments: [524_288, 786_432, 1_048_576], [147_456, 212_992, 278_528, 327_680])
func archiveSuffixBeforeChmodIsNotAReadReceipt(delivered: Int, offset: Int) throws {
  let entry = Entry(name: "Amostra.bin", size: (2 << 20) + 23, etag: "new")
  let path = "Extract/" + entry.name
  let file = FinderLocks.File(
    path: path, entry: entry, digest: Data(repeating: 7, count: 32),
    session: 42, initial: false, origin: .written, extractedAt: .now)
  let storage = FinderVersions(editing: true)
  var whole = try #require(storage.beginRead(path, entry, range: 0..<entry.size, session: 42))
  whole.received(Data(repeating: 3, count: delivered))
  storage.endRead(whole, success: false)
  try #require(storage.interrupted(path, file: file))
  // A suffix from the Mac's file cache can overlap bytes already sent
  // to the socket. The cache boundary is not a confirmed prefix.
  let request = storage.beginRead(path, entry, range: Int64(offset)..<entry.size, session: 42)
  #expect(request == nil)
  #expect(storage.interrupted(path, file: file))
  #expect(throws: Failure.self) { try storage.reviewed(path, entry: entry, session: 42) }
  #expect(throws: Failure.self) { try storage.take(path, ifMatch: nil, session: 42) }
}

@Test(arguments: ["gap", "middle", "version", "date", "session", "name", "size", "overlap"])
func onlyTheSameInterruptedArchiveCanKeepASuffix(_ mismatch: String) throws {
  let path = "Extract/File"
  let time = Date(timeIntervalSince1970: 100)
  let entry = Entry(name: "File", size: 8, modified: time, etag: "first")
  let file = FinderLocks.File(
    path: path, entry: entry, digest: Data(repeating: 7, count: 32),
    session: 42, initial: false, origin: .written, extractedAt: .now)
  let owner = FinderVersions(editing: true)
  var read = try #require(owner.beginRead(path, entry, range: 0..<8, session: 42))
  read.received(Data(repeating: 2, count: 4))
  if mismatch == "overlap" {
    let again = owner.beginRead(path, entry, range: 0..<8, session: 42)
    #expect(again == nil)
  }
  owner.endRead(read, success: false)
  let resumed = Entry(
    name: mismatch == "name" ? "Peer" : "File", size: mismatch == "size" ? 9 : 8,
    modified: time.addingTimeInterval(mismatch == "date" ? 1 : 0),
    etag: mismatch == "version" ? "peer" : "first")
  let start: Int64 = mismatch == "gap" ? 5 : 2
  let end: Int64 = mismatch == "middle" ? 6 : resumed.size
  let piece = owner.beginRead(
    path, resumed, range: start..<end, session: mismatch == "session" ? 43 : 42)
  #expect(piece == nil)
  #expect(!owner.interrupted(path, file: file))
  #expect(throws: Failure.self) { try owner.reviewed(path, entry: entry, session: 42) }
  #expect(throws: Failure.self) { try owner.take(path, ifMatch: nil, session: 42) }
}

@Test(arguments: ["metadata", "put", "wrong-token", "old", "ordinary", "other-folder", "opened"])
func archiveReopenCannotModifyOrRetireThePublishedFile(_ test: String) async throws {
  let locks = FinderLocks()
  let source = test == "ordinary" ? "Work/Temp" : "Work/.BC.T_123456"
  let target = test == "other-folder" ? "Other/Document" : "Work/Document"
  let digest = Data(repeating: 3, count: 32)
  let original = FinderLocks.File(
    path: source, entry: Entry(name: try #require(source.remoteName), size: 4),
    digest: digest, session: 42, initial: false, origin: test == "opened" ? .opened : .created)
  let (first, _) = try await locks.acquire(source, nil, native: true)
  try await locks.pin(source, token: first, original: original)
  try await locks.release(source, first)
  let move = try await locks.beginMove(source, to: target, header: nil)
  let entry = Entry(name: "Document", size: 4, etag: "moved")
  try move.confirm(target, entry: entry)
  try await locks.finishMove(move)
  let (token, expected) = try await locks.acquire(target, nil, native: true)
  let item = try #require(expected)
  #expect(item.digest == digest && item.path == target)
  if test != "put" && test != "metadata" {
    await #expect(throws: Failure.self) {
      try await locks.restrictToMetadata(
        target, token: test == "wrong-token" ? first : token,
        now: .now + .seconds(test == "old" ? 60 : 0))
    }
    try await locks.release(target, token)
    return
  }
  try await locks.restrictToMetadata(target, token: token)
  let (renewed, _) = try await locks.acquire(target, token, native: true)
  try #require(renewed == token)
  await #expect(throws: Failure.self) { try await locks.mutation(target, token) }
  await #expect(throws: Failure.self) {
    try await locks.beginMove(target, to: "Elsewhere", header: token)
  }
  if test == "put" {
    let issued = try await locks.begin(target, token, native: true, request: UUID())
    let update = try #require(issued)
    try #require(update.metadataOnly)
    await #expect(throws: Failure.self) {
      try await locks.confirm(target, update: update, result: item)
    }
  }
  try await locks.release(target, token)
  await #expect(throws: Failure.self) { try await locks.mutation(target, nil) }
  await #expect(throws: Failure.self) {
    try await locks.beginMove(target, to: "Elsewhere", header: nil)
  }
  await #expect(throws: Failure.self) {
    try await locks.begin(target, nil, native: true, request: UUID(), allowFinalFlush: true)
  }
}
