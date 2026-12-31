import CryptoKit
import Foundation
import Testing

@testable import MountCore

private struct SelectionFixture {
  let sample: PartialCopyFixture
  let storage: Storage
  let parent: LocalCopyFolder
  let plan: FolderSnapshot
  let root: URL
  var progress: URL { root.appending(path: "progress") }
  var tree: URL { root.appending(path: "contents") }
  let payload = Data("first".utf8)

  init() async throws {
    sample = try PartialCopyFixture()
    storage = try Storage(Account(sample.profile, secret: "fixture"))
    parent = try await LocalCopyFolder.inspect(sample.root)
    root = FolderCopy.staging(sample.destination)
    var draft = FolderSnapshot()
    draft.identity = Data(repeating: 1, count: 32)
    draft.files = ["first", "other"].map {
      .init(relative: $0, entry: Entry(name: $0, size: 5, etag: "\"start\""))
    }
    draft.bytes = 10
    plan = draft
  }

  func open(_ approval: CopyApproval? = nil) throws -> FolderCopy {
    try FolderCopy(sample.destination, plan: plan, selected: parent, choice: approval?.batch)
  }

  func seed() throws {
    let current = try open()
    try payload.write(to: tree.appending(path: "first"), options: .withoutOverwriting)
    try current.record(0, Data(SHA256.hash(data: payload)))
    try current.flush()
  }

  func review() async throws -> CopyApproval.Review {
    let proposed = CopyApproval(
      sample.destination, in: parent, from: storage, generation: storage.sessionGeneration)
    let result = try await proposed.reviewCheckpoint(for: "folder", isFolder: true)
    #expect(await storage.statistics().requests == 0)
    return result
  }
}

@Test func batchChoiceCountsOnlyCompleteRecordsAndReleasesTheLock() async throws {
  let f = try await SelectionFixture()
  defer { f.sample.finish() }
  guard case .fresh(let fresh) = try await f.review() else { throw Failure("Expected fresh name") }
  #expect(!FileManager.default.fileExists(atPath: f.root.path))
  try f.seed()
  #expect(throws: Failure.self) { try f.open(fresh) }
  do {
    let writer = try f.open()
    guard case .unavailable = try await f.review() else {
      throw Failure("Accepted an active writer")
    }
    withExtendedLifetime(writer) {}
  }
  let file = try FileHandle(forWritingTo: f.progress)
  try file.seekToEnd()
  try file.write(contentsOf: Data(repeating: 0x9A, count: 17))
  try file.close()
  let record = try Data(contentsOf: f.progress)
  guard case .batch(let approved, 1, true) = try await f.review() else {
    throw Failure("Torn record not reported")
  }
  let resumed = try f.open(approved)
  #expect(try resumed.proof(0) == Data(SHA256.hash(data: f.payload)))
  #expect(try resumed.proof(1) == nil)
  #expect(try Data(contentsOf: f.progress) == record)
  #expect(await f.storage.statistics().bytes == 0)
}

private enum ChangedBatch: CaseIterable, Sendable {
  case missing, copiedJournal, newReceipt, differentTree, switchedRoot, edited, trailingByte
}

@Test(arguments: ChangedBatch.allCases)
private func batchChoiceNeverAdoptsANewerTransfer(_ change: ChangedBatch) async throws {
  let f = try await SelectionFixture()
  defer { f.sample.finish() }
  try f.seed()
  guard case .batch(let approved, 1, false) = try await f.review() else {
    throw Failure("No valid batch")
  }
  let other = f.sample.root.appending(path: "preserved")
  let fm = FileManager.default
  switch change {
  case .missing:
    try fm.moveItem(at: f.root, to: other)
  case .copiedJournal, .differentTree, .switchedRoot:
    let name = change == .copiedJournal ? f.progress : (change == .differentTree ? f.tree : f.root)
    try fm.moveItem(at: name, to: other)
    try fm.copyItem(at: other, to: name)
  case .newReceipt:
    let peer = try f.open()
    try peer.record(1, Data(SHA256.hash(data: Data("other".utf8))))
  case .edited, .trailingByte:
    let writer = try FileHandle(forWritingTo: f.progress)
    if change == .edited { try writer.seek(toOffset: 33) } else { try writer.seekToEnd() }
    try writer.write(contentsOf: Data("!".utf8))
    try writer.close()
  }
  let before = try? Data(contentsOf: f.progress)
  #expect(throws: Failure.self) { try f.open(approved) }
  #expect((try? Data(contentsOf: f.progress)) == before)
  #expect(!fm.fileExists(atPath: f.sample.destination.path))
  if change == .missing {
    #expect(!fm.fileExists(atPath: f.root.path))
    #expect(try Data(contentsOf: other.appending(path: "contents/first")) == f.payload)
  } else {
    #expect(try Data(contentsOf: f.tree.appending(path: "first")) == f.payload)
  }
}

@Test(arguments: [
  "wrongIndex", "hardlink", "oversize", "invalid", "alias", "missing", "pipe", "shared",
])
private func batchChoicePreservesUnrecognizedJournals(_ fault: String) async throws {
  let f = try await SelectionFixture()
  defer { f.sample.finish() }
  try f.seed()
  let fm = FileManager.default
  let other = f.sample.root.appending(path: "original")
  let journal = try Data(contentsOf: f.progress)
  switch fault {
  case "hardlink": try fm.linkItem(at: f.progress, to: other)
  case "oversize":
    let file = try FileHandle(forWritingTo: f.progress)
    try file.truncate(atOffset: UInt64(FolderCopy.headerSize + 200_000 * FolderCopy.recordSize + 1))
    try file.close()
  case "invalid":
    var damaged = journal
    damaged[33] ^= 1
    try damaged.write(to: f.progress)
  case "wrongIndex":
    // A receipt copied verbatim to a second slot must not count twice.
    let file = try FileHandle(forWritingTo: f.progress)
    try file.seekToEnd()
    try file.write(contentsOf: journal.suffix(64))
    try file.close()
  case "shared":
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.root.path)
  default:
    try fm.moveItem(at: f.progress, to: other)
    if fault == "alias" { try fm.createSymbolicLink(at: f.progress, withDestinationURL: other) }
    if fault == "pipe" { try #require(mkfifo(f.progress.path, 0o600) == 0) }
  }
  let before = try FolderCopy.info(f.progress)
  guard case .unavailable = try await f.review() else { throw Failure("Accepted an invalid batch") }
  let after = try FolderCopy.info(f.progress)
  #expect(before?.st_size == after?.st_size && before?.st_ino == after?.st_ino)
  if fm.fileExists(atPath: other.path) { #expect(try Data(contentsOf: other) == journal) }
  #expect(try Data(contentsOf: f.tree.appending(path: "first")) == f.payload)
  #expect(!fm.fileExists(atPath: f.sample.destination.path))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BATCH_RECEIPTS"] == "1"))
private func batchChoiceReviewsMaximumJournalWithoutReadingTheTree() async throws {
  let f = try await SelectionFixture()
  defer { f.sample.finish() }
  try f.seed()
  let header = try Data(contentsOf: f.progress).prefix(32)
  let digest = Data(SHA256.hash(data: f.payload))
  let file = try FileHandle(forWritingTo: f.progress)
  try file.seekToEnd()
  var page = Data()
  for i in 1..<200_000 {
    page.append(FolderCopy.receipt(i, digest, identity: header))
    if page.count == 64 << 10 {
      try file.write(contentsOf: page)
      page.removeAll(keepingCapacity: true)
    }
  }
  try file.write(contentsOf: page)
  try file.close()
  let start = ContinuousClock.now
  let before = try ProcessSample()
  guard case .batch(_, 200_000, false) = try await f.review() else {
    throw Failure("Missing records")
  }
  let final = try ProcessSample()
  print(
    "BATCH_RECEIPTS 200000 records", start.duration(to: .now), "RSS delta", final.peak - before.peak
  )
}
