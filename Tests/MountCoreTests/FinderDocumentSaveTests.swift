import CryptoKit
import Foundation
import Testing

@testable import MountCore

private let documentPath = "Projetos/Relatório 1.txt"
private let sibling = documentPath + ".sb-fA1c3045-0Ka9b1"
private let directory = "Projetos/(A Document Being Saved By Editor)"
private let mac = ["user-agent": "WebDAVFS/3.0.0"]
private let body = Data("original".utf8)
private let originalHash = Data(SHA256.hash(data: body))

@Test func finderDocumentNamesRequireTheNativeSaveSequence() throws {
  let folders = FinderCheckpoints()
  func candidate(
    _ source: String, to target: String = documentPath, headers: [String: String] = mac,
    session: UInt64 = 4
  ) -> Bool {
    FinderDocumentSave.recognizes(
      source, to: target, headers: headers, session: session, folders: folders)
  }
  #expect(candidate(sibling))
  #expect(candidate(sibling, headers: mac.merging(["overwrite": "T"]) { _, v in v }))
  #expect(!candidate(sibling, headers: mac.merging(["overwrite": "F"]) { _, v in v }))
  #expect(!candidate(sibling, headers: [:]))
  #expect(!candidate(sibling, headers: ["user-agent": "Other/1.0"]))
  #expect(!candidate(sibling, to: "Relatório 1.txt"))
  for suffix in [
    ".sb-1234567-123456", ".sb-1234567X-123456", ".sb-deadbeef-1234@6",
    ".sb-ABCD0123-123456.tmp", ".SB-01234567-ABCDEF",
  ] {
    #expect(!candidate(documentPath + suffix))
  }
  let nested = directory.appendingRemote("Relatório 1.txt")
  #expect(!candidate(nested))
  let proof = try #require(FinderSaveFolder(directory))
  let now = ContinuousClock.now
  folders.createdFolder(directory, session: 4, save: proof, now: now)
  #expect(candidate(nested))
  #expect(!candidate(nested, session: 3))
  #expect(!candidate(nested, to: "Projetos/Outro.txt"))
  #expect(!candidate(nested, to: "Outros/Relatório 1.txt"))
  #expect(folders.saveFolder(directory, session: 4, now: now + .seconds(60)) == nil)
  let later = now + .seconds(150)
  folders.completedSave(proof, session: 3, now: later)
  #expect(folders.saveFolder(directory, session: 4, now: later) == nil)
  folders.completedSave(proof, session: 4, now: later)
  #expect(folders.saveFolder(directory, session: 4, now: later) === proof)
  folders.forgetFolder(directory)
  folders.completedSave(proof, session: 4, now: later)
  #expect(folders.saveFolder(directory, session: 4, now: later) == nil)
  #expect(!candidate(nested))
  let replacement = try #require(FinderSaveFolder(directory))
  folders.createdFolder(directory, session: 4, save: replacement, now: now)
  folders.completedSave(proof, session: 4, now: later)
  #expect(folders.saveFolder(directory, session: 4, now: later) == nil)
  for name in ["(A Document Being Saved By )", "Document Being Saved By x", "normal"] {
    #expect(FinderSaveFolder(name) == nil)
  }
}

@Test func finderDocumentFolderRejectsNewChildrenAndChangedReservations() throws {
  let folder = try #require(FinderSaveFolder(directory))
  let name = FinderReservations.name(UUID(), proof: originalHash)
  let reservation = Entry(name: name)
  let sidecar = directory.appendingRemote("._Relatório 1.txt")
  #expect(throws: Failure.self) { try folder.require([], at: directory) }
  folder.displaced(directory.appendingRemote(name))
  folder.moved(sidecar, to: "Projetos/._Relatório 1.txt")
  #expect(!folder.beginCleanup())
  folder.moved(directory.appendingRemote("Relatório 1.txt"), to: documentPath)
  #expect(folder.beginCleanup())
  #expect(!folder.beginCleanup())
  try folder.require([reservation], at: directory)
  #expect(throws: Failure.self) { try folder.require([reservation], at: directory + " 2") }
  for wrong in [
    [Entry](), [Entry(name: name, size: 1)], [Entry(name: name, directory: true)],
    [Entry(name: "peer")], [reservation, Entry(name: "peer")], [reservation, reservation],
  ] {
    #expect(throws: Failure.self) { try folder.require(wrong, at: directory) }
  }
  #expect(throws: Failure.self) { try folder.marker(at: directory) }
  let marker = try #require(FinderSaveFolder(directory))
  marker.created(version: "version-1")
  #expect(throws: Failure.self) { try marker.marker(at: directory) }
  marker.moved(directory.appendingRemote("Relatório 1.txt"), to: documentPath)
  #expect(try marker.marker(at: directory) == "version-1")
  marker.created(version: "version-2")
  #expect(throws: Failure.self) { try marker.marker(at: directory) }
}
@Test func finderDocumentSaveRequiresAnUnchangedCompleteReadOrMyLastWrite() throws {
  let versions = FinderVersions(editing: true)
  let entry = Entry(name: "Relatório 1.txt", size: Int64(body.count))
  func review(_ item: FinderLocks.File? = nil) -> FinderDocumentSave {
    FinderDocumentSave(target: documentPath, versions: versions, previous: item)
  }
  var file = FinderLocks.File(
    path: documentPath, entry: entry, digest: originalHash,
    session: 9, initial: false)
  #expect(try review().review(documentPath, current: nil, session: 9) == nil)
  #expect(throws: Failure.self) { try review().review(documentPath, current: entry, session: 9) }
  #expect(throws: Failure.self) {
    try review(file).review(documentPath, current: entry, session: 9)
  }
  file.origin = .written
  let written = review(file)
  #expect(try written.review(documentPath, current: entry, session: 9)?.digest == originalHash)
  #expect(throws: Failure.self) { try written.review(documentPath, current: nil, session: 9) }
  var partial = try #require(
    versions.beginRead(documentPath, entry, range: 0..<2, session: 9))
  partial.received(body.prefix(2))
  versions.endRead(partial, success: true)
  #expect(throws: Failure.self) { try written.review(documentPath, current: entry, session: 9) }
  let other = FinderVersions(editing: true)
  var full = try #require(other.beginRead(documentPath, entry, range: 0..<entry.size, session: 9))
  full.received(body)
  other.endRead(full, success: true)
  let read = FinderDocumentSave(target: documentPath, versions: other, previous: nil)
  #expect(try read.review(documentPath, current: entry, session: 9)?.digest == originalHash)
  #expect(throws: Failure.self) { try read.review(documentPath, current: nil, session: 9) }
  #expect(throws: Failure.self) { try read.review(documentPath, current: entry, session: 10) }
  var changed = entry
  changed.modified.addTimeInterval(1)
  #expect(throws: Failure.self) { try read.review(documentPath, current: changed, session: 9) }
}

@Test func finderDocumentMoveOnlyPromotesAProvenCreationAndProtectsBothPaths() async throws {
  let locks = FinderLocks()
  let versions = FinderVersions(editing: true)
  let temporary = try #require(sibling.remoteName)
  let empty = FinderLocks.File(
    path: sibling, entry: Entry(name: temporary), digest: Data(SHA256.hash(data: Data())),
    session: 4, initial: true)
  let staged = FinderLocks.File(
    path: sibling, entry: Entry(name: temporary, size: Int64(body.count)), digest: originalHash,
    session: 4, initial: false)
  let noProof = try await locks.beginMove(
    sibling, to: documentPath, header: nil, reviewing: versions)
  #expect(noProof.save == nil)
  await locks.cancelMove(noProof)
  let unrelated = FinderLocks()
  try await unrelated.closedAfterWrite(sibling, file: staged)
  let ordinary = try await unrelated.beginMove(
    sibling, to: documentPath, header: nil, reviewing: versions)
  #expect(ordinary.save == nil)
  await unrelated.cancelMove(ordinary)
  try await locks.remember(sibling, creation: empty)
  let (token, _) = try await locks.acquire(sibling, nil, native: true)
  let request = try await locks.begin(sibling, token, native: true, request: UUID())
  let upload = try #require(request)
  try await locks.confirm(sibling, update: upload, result: staged)
  try await locks.release(sibling, token)
  let (blocked, _) = try await locks.acquire(documentPath, nil, native: true)
  await #expect(throws: Failure.self) {
    try await locks.beginMove(sibling, to: documentPath, header: nil, reviewing: versions)
  }
  try await locks.release(documentPath, blocked)
  let save = try await locks.beginMove(sibling, to: documentPath, header: nil, reviewing: versions)
  #expect(save.save != nil && save.file?.digest == originalHash)
  await locks.cancelMove(save, failed: true)
  for path in [documentPath, sibling] {
    await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
    await #expect(throws: Failure.self) {
      try await locks.beginMove(path, to: "another-name", header: nil)
    }
  }
}

@Test func finderDocumentConflictSurvivesAReleaseWithoutAnAttachedVersion() async throws {
  let locks = FinderLocks()
  let start = ContinuousClock.now
  let (token, original) = try await locks.acquire(documentPath, nil, native: true, now: start)
  #expect(original == nil)
  await locks.refuseCleanup(documentPath, now: start)
  try await locks.release(documentPath, token, now: start)
  await #expect(throws: Failure.self) { try await locks.mutation(documentPath, nil) }
  await #expect(throws: Failure.self) {
    try await locks.beginMove(documentPath, to: sibling, header: nil)
  }
  #expect(try await locks.mutation(documentPath, nil, now: start + .seconds(600)) == nil)
}

@Test func finderDocumentEmptySaveNeedsANativeOpenAndDoesNotSurviveARealWrite() async throws {
  let hash = Data(SHA256.hash(data: Data()))
  let leaf = try #require(sibling.remoteName)
  let blank = FinderLocks.File(
    path: sibling, entry: Entry(name: leaf), digest: hash, session: 9, initial: true)
  let versions = FinderVersions(editing: true)
  for proof in ["unopened", "foreign", "open", "closed", "failed", "filled"] {
    let locks = FinderLocks()
    try await locks.remember(sibling, creation: blank)
    var header: String?
    if proof != "unopened" {
      let info = try await locks.acquire(sibling, nil, native: proof != "foreign")
      if proof == "open" {
        header = info.token
      } else {
        if proof == "filled" {
          let ticket = try await locks.begin(sibling, info.token, native: true, request: UUID())
          let update = try #require(ticket)
          let result = FinderLocks.File(
            path: sibling, entry: Entry(name: leaf, size: 8), digest: originalHash, session: 9,
            initial: false)
          try await locks.confirm(sibling, update: update, result: result)
        }
        try await locks.release(sibling, info.token, failed: proof == "failed")
      }
    }
    if ["unopened", "foreign", "failed"].contains(proof) {
      await #expect(throws: Failure.self) {
        try await locks.beginMove(sibling, to: documentPath, header: header, reviewing: versions)
      }
      continue
    }
    let move = try await locks.beginMove(
      sibling, to: documentPath, header: header, reviewing: versions)
    let file = try #require(move.file)
    let save = try #require(move.save)
    let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var profile = Profile()
    profile.kind = .sftp
    profile.root = "Project"
    profile.host = "fixture.invalid"
    if proof == "filled" {
      #expect(file.emptyDocument == nil)
      #expect(throws: Failure.self) {
        try save.prepareEmpty(file, profile: profile, root: base)
      }
      continue
    }
    #expect(file.emptyDocument == documentPath && save.journal == nil)
    let changed = FinderLocks.File(
      path: file.path, entry: file.entry, digest: originalHash, session: file.session,
      initial: file.initial, origin: file.origin, emptyDocument: file.emptyDocument,
      reservedAt: file.reservedAt)
    #expect(throws: Failure.self) {
      try save.prepareEmpty(changed, profile: profile, root: base)
    }
    try save.prepareEmpty(file, profile: profile, root: base)
    let journal = try #require(save.journal)
    let record = try PendingUpload(folder: journal.folder)
    #expect(record.path == sibling && record.documentDestination == documentPath)
    #expect(record.sealedUpload == hash && !record.canRecover)
    let remote = Remote(Account(profile, secret: "test-only"))
    try save.requireStage(sibling, file: file, as: documentPath, on: remote)
    try Data("Later content".utf8).write(to: journal.file)
    #expect(throws: Failure.self) {
      try save.requireStage(sibling, file: file, as: documentPath, on: remote)
    }
  }
}
