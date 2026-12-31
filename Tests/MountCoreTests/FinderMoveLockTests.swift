import Foundation
import Testing

@testable import MountCore

private let originalMoveFile = FinderLocks.File(
  path: "before", entry: Entry(name: "before", size: 17), digest: Data(repeating: 7, count: 32),
  session: 42, initial: false)

@Test func finderMoveTransfersTheLiveLockAndOriginalBytes() async throws {
  let table = FinderLocks()
  let source = originalMoveFile.path
  let target = "folder/Café"
  let (token, _) = try await table.acquire(source, nil, native: true)
  try await table.pin(source, token: token, original: originalMoveFile)
  await #expect(throws: Failure.self) { try await table.beginMove(source, to: target, header: nil) }
  let transfer = try await table.beginMove(source, to: target, header: token)
  #expect(transfer.file?.digest == originalMoveFile.digest)
  for name in [source, target] {
    await #expect(throws: Failure.self) { try await table.mutation(name, token) }
    await #expect(throws: Failure.self) { try await table.release(name, token) }
    await #expect(throws: Failure.self) { try await table.acquire(name, token, native: true) }
    await #expect(throws: Failure.self) {
      try await table.begin(name, token, native: true, request: UUID())
    }
    await #expect(throws: Failure.self) {
      try await table.beginMove(name, to: "new", header: token)
    }
    await #expect(throws: Failure.self) {
      try await table.beginMove("another", to: name, header: nil)
    }
  }
  let resolved = target.decomposedStringWithCanonicalMapping
  let entry = Entry(name: try #require(resolved.remoteName), size: 17, etag: "\"new\"")
  #expect(throws: Failure.self) { try transfer.confirm("other/Café", entry: entry) }
  #expect(throws: Failure.self) { try transfer.confirm(target, entry: entry) }
  #expect(throws: Failure.self) {
    try transfer.confirm(resolved, entry: Entry(name: entry.name, size: 18))
  }
  #expect(throws: Failure.self) {
    try transfer.confirm(resolved, entry: Entry(name: entry.name, directory: true, size: 17))
  }
  try transfer.confirm(resolved, entry: entry)
  #expect(throws: Failure.self) { try transfer.confirm(resolved, entry: entry) }
  try await table.finishMove(transfer)
  await #expect(throws: Failure.self) { try await table.finishMove(transfer) }
  await #expect(throws: Failure.self) { try await table.release(source, token) }
  await #expect(throws: Failure.self) { try await table.release(target, "unknown") }
  try await table.release(target, token)
  let flush = try await table.begin(
    target, nil, native: true, request: UUID(), allowFinalFlush: true)
  let next = try #require(flush)
  #expect(next.afterUnlock && !next.file.initial)
  #expect(next.file.entry == entry && next.file.path.utf8.elementsEqual(resolved.utf8))
  #expect(next.file.digest == originalMoveFile.digest && next.file.session == 42)
  await #expect(throws: Failure.self) {
    try await table.begin(source, nil, native: true, request: UUID(), allowFinalFlush: true)
  }
  let creation = FinderLocks.File(
    path: source, entry: Entry(name: source), digest: Data(count: 32), session: 43, initial: true)
  try await table.remember(source, creation: creation)
  #expect(try await table.mutation(source, nil)?.session == 43)
}

@Test func finderMoveDoesNotStealALockOrFinishACanceledTransfer() async throws {
  let table = FinderLocks()
  let source = originalMoveFile.path
  let target = "after"
  let (token, _) = try await table.acquire(source, nil, native: true)
  try await table.pin(source, token: token, original: originalMoveFile)
  let (other, _) = try await table.acquire(target, nil, native: true)
  await #expect(throws: Failure.self) {
    try await table.beginMove(source, to: target, header: token + other)
  }
  try await table.release(target, other)
  let canceled = try await table.beginMove(source, to: target, header: token)
  await table.cancelMove(canceled)
  let noReceipt = try await table.beginMove(source, to: target, header: token)
  try canceled.confirm(target, entry: Entry(name: target, size: 17))
  await table.cancelMove(canceled)
  await #expect(throws: Failure.self) { try await table.finishMove(canceled) }
  await #expect(throws: Failure.self) { try await table.finishMove(noReceipt) }
  try await table.release(source, token)
  #expect(try await table.mutation(target, nil) == nil)
  let unlocked = try await table.beginMove(source, to: target, header: nil)
  try unlocked.confirm(target, entry: Entry(name: target, size: 17))
  try await table.finishMove(unlocked)
  #expect(try await table.mutation(target, nil)?.digest == originalMoveFile.digest)
  await #expect(throws: Failure.self) { try await table.mutation(source, nil) }
}

@Test func finderMoveRequiresAVersionOnBothSidesWhenTheOriginalHasNoHash() async throws {
  let table = FinderLocks()
  let pinned = FinderLocks.File(
    path: "first", entry: Entry(name: "first", size: 8, etag: "\"before\""),
    digest: nil, session: 1, initial: false)
  let token = try await table.acquire("first", nil, native: true).token
  try await table.pin("first", token: token, original: pinned)
  let change = try await table.beginMove("first", to: "last", header: token)
  #expect(throws: Failure.self) { try change.confirm("last", entry: Entry(name: "last", size: 8)) }
  try change.confirm("last", entry: Entry(name: "last", size: 8, etag: "\"after\""))
  try await table.finishMove(change, now: .now + .seconds(601))
  let closed = try await table.mutation("last", nil, now: .now + .seconds(602))
  #expect(closed?.entry.etag == "\"after\"")
  #expect(closed?.digest == nil)
}

@Test func finderClosedUnboundSaveCanContinueButFailureBlocksCleanup() async throws {
  let table = FinderLocks()
  let path = "Document"
  let saved = FinderLocks.File(
    path: path, entry: Entry(name: path, size: 15), digest: Data(repeating: 1, count: 32),
    session: 7, initial: false)
  try await table.closedAfterWrite(path, file: saved)
  let result = try await table.begin(
    path, nil, native: true, request: UUID(), allowFinalFlush: true)
  let write = try #require(result)
  #expect(write.afterUnlock && write.file.entry == saved.entry)
  await #expect(throws: Failure.self) { try await table.closedAfterWrite(path, file: saved) }
  try await table.release(path, write.token)
  await #expect(throws: Failure.self) { try await table.mutation(path, nil) }
  let start = ContinuousClock.now
  await table.refuseCleanup("other", now: start)
  await #expect(throws: Failure.self) {
    try await table.mutation("other", nil, now: start + .seconds(599))
  }
  #expect(try await table.mutation("other", nil, now: start + .seconds(600)) == nil)
}
