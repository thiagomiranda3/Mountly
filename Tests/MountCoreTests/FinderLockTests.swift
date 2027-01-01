import Foundation
import Testing

@testable import MountCore

@Test func finderTracksTheFirstWriteThroughCloseAndCleanup() async throws {
  let table = FinderLocks()
  let entry = Entry(name: "Café.txt")
  let initial = FinderLocks.File(
    path: entry.name, entry: entry, digest: Data(repeating: 0, count: 32), session: 5, initial: true
  )
  let path = entry.name.decomposedStringWithCanonicalMapping
  try await table.remember(path, creation: initial)
  let (token, created) = try await table.acquire(path, nil, native: true)
  try #require(created?.entry == entry)
  let headers = "(<" + token + ">)"
  let refreshed = try await table.acquire(path, headers, native: true)
  #expect(refreshed.token == token && refreshed.expected == nil)
  let update = try await table.begin(path, headers, native: true, request: UUID())
  let ticket = try #require(update)
  #expect(ticket.file.initial)
  await #expect(throws: Failure.self) {
    try await table.begin(path, headers, native: true, request: UUID())
  }
  await #expect(throws: Failure.self) {
    try await table.mutation(path, headers)
  }
  let changed = FinderLocks.File(
    path: initial.path, entry: Entry(name: entry.name, size: 7),
    digest: Data(repeating: 12, count: 32), session: 5, initial: false)
  try await table.confirm(path, update: ticket, result: changed)
  await #expect(throws: Failure.self) {
    try await table.confirm(path, update: ticket, result: changed)
  }
  try await table.release(path, token)
  let pinned = try await table.mutation(entry.name, nil)
  #expect(pinned?.entry == changed.entry && pinned?.digest == changed.digest)
  await table.removed(path, previous: initial)
  #expect(try await table.mutation(path, nil) != nil)
  await table.removed(path, previous: changed)
  #expect(try await table.mutation(path, nil) == nil)
}

@Test func finderClosedEmptyFileBecomesAnOrdinaryDocument() async throws {
  let table = FinderLocks()
  let path = "blank"
  let now = ContinuousClock.now
  let initial = FinderLocks.File(
    path: path, entry: Entry(name: path), digest: Data(repeating: 0, count: 32), session: 6,
    initial: true)
  try await table.remember(path, creation: initial, now: now)
  let first = try await table.acquire(path, nil, native: true, now: now)
  try await table.release(path, first.token, now: now)
  let next = try await table.acquire(path, nil, native: true, now: now)
  #expect(next.expected?.initial == false && next.token != first.token)
  let pending = try await table.begin(path, next.token, native: true, request: UUID(), now: now)
  #expect(pending?.file.initial == false)
  let past = now + .seconds(601)
  await #expect(throws: Failure.self) {
    try await table.begin(path, next.token, native: true, request: UUID(), now: past)
  }
  await #expect(throws: Failure.self) {
    try await table.acquire(path, next.token, native: true, now: past)
  }
}

@Test func finderOverflowRefusesCleanupInsteadOfForgettingAnUnexpiredCreation() async throws {
  let table = FinderLocks()
  let now = ContinuousClock.now
  let payload = Data(repeating: 0, count: 32)
  for index in 0...1024 {
    let name = "File-\(index)"
    let created = FinderLocks.File(
      path: name, entry: Entry(name: name), digest: payload, session: 5, initial: true)
    try await table.remember(name, creation: created, now: now)
  }
  await #expect(throws: Failure.self) {
    try await table.mutation("File-0", nil, now: now)
  }
  await #expect(throws: Failure.self) {
    try await table.acquire("File-3", nil, native: true, now: now)
  }
  for name in ["File-1024", "File-1000"] {
    let ticket = try await table.acquire(name, nil, native: true, now: now)
    #expect(ticket.expected?.initial == true)
    try await table.release(name, ticket.token, now: now)
  }
  let later = now + .seconds(601)
  #expect(try await table.mutation("File-0", nil, now: later) == nil)
}

@Test func finderDoesNotWriteWhileAcquiringAnExistingFile() async throws {
  let table = FinderLocks()
  let name = "Café.pdf"
  let opened = try await table.acquire(name, nil, native: true)
  await #expect(throws: Failure.self) {
    try await table.begin(name, opened.token, native: true, request: UUID())
  }
  let original = FinderLocks.File(
    path: name, entry: Entry(name: name, size: 5), digest: Data(repeating: 2, count: 32),
    session: 1, initial: false)
  try await table.pin(name, token: opened.token, original: original)
  await #expect(throws: Failure.self) {
    try await table.pin(name, token: opened.token, original: original)
  }
  let ticket = try await table.begin(name, opened.token, native: true, request: UUID())
  #expect(ticket?.file.entry == original.entry)
}

@Test func finderFailedCloseCannotAuthorizeCleanupOfAnUnchangedFile() async throws {
  let locks = FinderLocks()
  let path = "kept"
  let original = FinderLocks.File(
    path: path, entry: Entry(name: path, size: 42),
    digest: Data(repeating: 7, count: 32), session: 5, initial: false)
  let first = try await locks.acquire(path, nil, native: true)
  try await locks.pin(path, token: first.token, original: original)
  _ = try await locks.begin(path, first.token, native: true, request: UUID())
  try await locks.release(path, first.token)
  await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
  let next = try await locks.acquire(path, nil, native: true)
  await #expect(throws: Failure.self) { try await locks.mutation(path, next.token) }
  let saved = try await locks.begin(path, next.token, native: true, request: UUID())
  try await locks.confirm(path, update: try #require(saved), result: original)
  try await locks.release(path, next.token)
  #expect(try await locks.mutation(path, nil)?.entry == original.entry)
}

@Test func finderCleanupOnlyResumesANewTwiceOpenedEmptyFile() async throws {
  let table = FinderLocks()
  let now = ContinuousClock.now
  for name in ["timely", "late"] {
    let created = FinderLocks.File(
      path: name, entry: Entry(name: name), digest: Data(repeating: 0, count: 32), session: 4,
      initial: true)
    try await table.remember(name, creation: created, now: now)
    for step in 1...2 {
      let token = try await table.acquire(name, nil, native: true, now: now).token
      try await table.release(name, token, now: now)
      let file = try #require(try await table.mutation(name, nil, now: now))
      let start = name == "late" ? now + .seconds(11) : now
      let resumed = await table.resumeAfterRefusal(name, file: file, now: start)
      #expect(resumed == (step == 2 && name == "timely"))
    }
    let save = try await table.acquire(name, nil, native: true, now: now + .seconds(12))
    #expect(save.expected?.initial == (name == "timely"))
  }
}

@Test func finderFinalFlushOwnsTheClosedVersionOnlyUntilItFinishes() async throws {
  let locks = FinderLocks()
  let path = "Notas"
  let original = FinderLocks.File(
    path: path, entry: Entry(name: path, size: 3), digest: Data(repeating: 5, count: 32),
    session: 28, initial: false)
  let first = try await locks.acquire(path, nil, native: true)
  try await locks.pin(path, token: first.token, original: original)
  try await locks.release(path, first.token)
  let ordinary = try await locks.begin(
    path, nil, native: false, request: UUID(), allowFinalFlush: true)
  #expect(ordinary == nil)
  let late = try await locks.begin(path, nil, native: true, request: UUID(), allowFinalFlush: true)
  let lease = try #require(late)
  #expect(lease.afterUnlock && lease.file.entry == original.entry && lease.file.session == 28)
  await #expect(throws: Failure.self) { try await locks.acquire(path, nil, native: true) }
  await #expect(throws: Failure.self) {
    try await locks.begin(path, nil, native: true, request: UUID(), allowFinalFlush: true)
  }
  await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
  let saved = FinderLocks.File(
    path: path, entry: Entry(name: path, size: 12), digest: Data(repeating: 8, count: 32),
    session: 28, initial: false)
  try await locks.confirm(path, update: lease, result: saved)
  #expect(try await locks.mutation(path, nil)?.digest == saved.digest)
  let next = try await locks.begin(path, nil, native: true, request: UUID(), allowFinalFlush: true)
  let failed = try #require(next)
  #expect(failed.file.entry == saved.entry)
  try await locks.release(path, failed.token)
  await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
  await #expect(throws: Failure.self) {
    try await locks.begin(path, nil, native: true, request: UUID(), allowFinalFlush: true)
  }
  let retry = try await locks.acquire(path, nil, native: true)
  #expect(retry.expected?.entry == saved.entry)
}

@Test func finderSlowSelectionUsesOnlyLiveProgressFromTheSameFolderAndSession() async throws {
  let now = ContinuousClock.now
  let name = "Café/Notas"
  let marker = "Café/._Dados"
  let folder = "Café/Dados"
  for scenario in [
    "live", "missing", "no-progress", "other", "spelling", "session",
    "prior", "forgotten", "expired", "too-old", "future",
  ] {
    let locks = FinderLocks()
    let controls = FinderCheckpoints()
    let created = FinderLocks.File(
      path: name, entry: Entry(name: "Notas"), digest: Data(repeating: 0, count: 32), session: 4,
      initial: true)
    try await locks.remember(name, creation: created, now: now)
    for _ in 0..<2 {
      let token = try await locks.acquire(name, nil, native: true, now: now).token
      try await locks.release(name, token, now: now)
    }
    let at = now + .seconds(scenario == "too-old" ? 60 : 18)
    let path =
      scenario == "other"
      ? "A/Dados" : (scenario == "spelling" ? folder.decomposedStringWithCanonicalMapping : folder)
    let session: UInt64 = scenario == "session" ? 5 : 4
    if scenario != "missing" {
      controls.createdFolder(
        path, session: session, now: now + .seconds(scenario == "prior" ? -1 : 3))
    }
    if scenario != "no-progress" {
      let age = scenario == "future" ? -1 : scenario == "expired" ? 10 : 1
      let key = path == folder ? marker : "A/._Dados"
      controls.progress(key, session: session, now: at - .seconds(age))
    }
    if scenario == "forgotten" { controls.remove(marker) }
    let file = try #require(try await locks.mutation(name, nil, now: at))
    let resumed = await locks.resumeAfterRefusal(name, file: file, checkpoints: controls, now: at)
    #expect(resumed == (scenario == "live"), "case \(scenario)")
    let expected = try await locks.acquire(name, nil, native: true, now: at).expected
    #expect(expected?.initial == (scenario == "live"), "case \(scenario)")
    #expect(expected?.entry == file.entry && expected?.digest == file.digest)
  }
}

@Test func finderOverflowKeepsUnrelatedPathsAvailableDuringRepeatedLargeCopies() async throws {
  let table = FinderLocks()
  let now = ContinuousClock.now
  let payload = Data(repeating: 0, count: 32)
  func batch(_ base: Int, at instant: ContinuousClock.Instant) async throws {
    for n in base..<(base + 20_000) {
      let name = n == base ? "Caf\u{00e9}-\(base)" : "Image-\(n)"
      let creation = FinderLocks.File(
        path: name, entry: Entry(name: name), digest: payload, session: 7, initial: true)
      try await table.remember(name, creation: creation, now: instant)
    }
  }

  try await batch(0, at: now)
  // A missing witness for the old path is never a grant to remove it.
  await #expect(throws: Failure.self) {
    try await table.mutation("Cafe\u{0301}-0", nil, now: now)
  }
  // Swift randomizes path hashes per process. An occasional collision
  // can conservatively refuse one name, never all unrelated names.
  var accepted = 0
  for index in 0..<32 {
    let path = "New document \(index)"
    if let independent = try? await table.acquire(path, nil, native: true, now: now) {
      #expect(independent.expected == nil)
      try await table.release(path, independent.token, now: now)
      accepted += 1
    }
  }
  #expect(accepted >= 31)
  let second = now + .seconds(510)
  try await batch(20_000, at: second)
  for name in ["Image-5", "Image-20", "Image-19999", "Image-20005", "Image-30000"] {
    await #expect(throws: Failure.self) {
      try await table.mutation(name, nil, now: second)
    }
  }
  let third = now + .seconds(610)
  try await batch(40_000, at: third)
  for name in ["Image-20005", "Image-39999", "Image-40005"] {
    await #expect(throws: Failure.self) {
      try await table.mutation(name, nil, now: third)
    }
  }
  #expect(try await table.mutation("Image-5", nil, now: third + .seconds(600)) == nil)
  #expect(try await table.mutation("Image-40005", nil, now: third + .seconds(600)) == nil)
}

@Test func finderPreviewKeepsCleanupBlockedUntilAVerifiedWrite() async throws {
  let locks = FinderLocks()
  let path = "Folder/Café"
  let other = path.decomposedStringWithCanonicalMapping
  let item = Entry(name: "Café", size: 13, etag: "\"version\"")
  func file(_ name: String, _ entry: Entry, _ session: UInt64, _ digest: Data?) -> FinderLocks.File
  {
    FinderLocks.File(path: name, entry: entry, digest: digest, session: session, initial: false)
  }
  var preview = file(path, item, 42, nil)
  preview.origin = .preview
  let first = try await locks.acquire(other, nil, native: true)
  await locks.refuseOpen(other, token: first.token, protect: true, preview: preview)
  await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
  await #expect(throws: Failure.self) { try await locks.beginMove(other, to: "New", header: nil) }
  await #expect(throws: Failure.self) {
    try await locks.begin(path, nil, native: true, request: UUID(), allowFinalFlush: true)
  }
  await #expect(throws: Failure.self) { try await locks.acquire(path, nil, native: false) }

  let retry = try await locks.acquire(path, nil, native: true)
  #expect(retry.expected?.origin == .preview)
  await #expect(throws: Failure.self) { try await locks.acquire(path, retry.token, native: true) }
  await #expect(throws: Failure.self) {
    try await locks.begin(path, retry.token, native: true, request: UUID())
  }
  let digest = Data(repeating: 4, count: 32)
  var changed = item
  changed.etag = "\"new\""
  for invalid in [
    preview, file(path, item, 42, nil), file(path, item, 41, digest),
    file(other, item, 42, digest), file(path, changed, 42, digest),
    file(path, item, 42, digest.prefix(31)),
  ] {
    await #expect(throws: Failure.self) {
      try await locks.pin(path, token: retry.token, original: invalid)
    }
  }
  await locks.refuseOpen(path, token: retry.token, protect: true)
  let next = try await locks.acquire(other, nil, native: true)
  #expect(next.expected?.origin == .preview)
  let original = file(path, item, 42, digest)
  try await locks.pin(other, token: next.token, original: original)
  await #expect(throws: Failure.self) { try await locks.mutation(path, next.token) }
  let update = try #require(try await locks.begin(path, next.token, native: true, request: UUID()))
  try await locks.confirm(path, update: update, result: file(path, changed, 42, digest))
  try await locks.release(other, next.token)
  #expect(try await locks.mutation(path, nil)?.entry == changed)
}

@Test func finderPreviewCannotSupersedeAnotherFailedRequest() async throws {
  let locks = FinderLocks()
  let path = "Original"
  let first = try await locks.acquire(path, nil, native: true)
  let preview = FinderLocks.File(
    path: path, entry: Entry(name: path), digest: nil, session: 5, initial: false, origin: .preview)
  await locks.refuseCleanup(path)
  await locks.refuseOpen(path, token: first.token, protect: true, preview: preview)
  await #expect(throws: Failure.self) { try await locks.acquire(path, nil, native: true) }
  await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
}
