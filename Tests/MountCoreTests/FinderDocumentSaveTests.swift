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

@Test func finderDocumentCleanupSurvivesSleepAndEvictionWithoutGrantingAccess() throws {
  let folders = FinderCheckpoints()
  let proof = try #require(FinderSaveFolder(directory))
  let early = directory.appendingRemote("Peer.bin")
  let nested = directory.appendingRemote("New/Peer.bin")
  let other = "Elsewhere".appendingRemote(try #require(directory.remoteName))
  let t = ContinuousClock.now
  #expect(!folders.protectsCleanup(early, now: t))
  folders.createdFolder(directory, session: 4, save: proof, now: t)
  #expect(!folders.protectsCleanup(other, now: t))
  #expect(!folders.protectsCleanup(directory + "2/Peer.bin", now: t))
  #expect(folders.saveFolder(directory, session: 5, now: t) == nil)
  for value in [directory, early, nested] {
    #expect(folders.protectsCleanup(value, now: t))
    #expect(folders.protectsCleanup(value, now: t + .seconds(60)))
  }
  for i in 1...130 {
    folders.createdFolder("Ordinary-\(i)", session: 4, now: t)
  }
  #expect(folders.saveFolder(directory, session: 4, now: t) == nil)
  #expect(folders.protectsCleanup(early, now: t))
  folders.forgetFolder(directory)
  #expect(folders.protectsCleanup(nested, now: t + .seconds(599)))
  #expect(!folders.protectsCleanup(early, now: t + .seconds(601)))
  let late = t + .seconds(900)
  folders.completedSave(proof, session: 4, now: late)
  #expect(folders.protectsCleanup(early, now: late))
  #expect(folders.saveFolder(directory, session: 4, now: late) == nil)
}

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

@Test func finderPackageDisplacementRequiresExactSiblingOfSameName() {
  let suffix = ".sb-b206767f-gi2QWX"
  for name in ["New", "D/Relatório.rtfd", directory + "/Demo.app"] {
    #expect(FinderDocumentSave.displacesDirectory(name, to: name + suffix))
    for target in [name + ".sb", name + suffix + "2", name + "2" + suffix, "D/" + name + suffix] {
      #expect(!FinderDocumentSave.displacesDirectory(name, to: target))
    }
  }
}

@Test func finderRefusedPackageOnlyRetiresItsOwnEmptyWrapperOnce() throws {
  let child = directory.appendingRemote("New.rtfd")
  let folder = try #require(FinderSaveFolder(directory))
  folder.refusedPackage(at: "New.rtfd")
  folder.refusedPackage(at: child.appendingRemote("child"))
  #expect(!folder.beginCleanup())
  folder.refusedPackage(at: child)
  #expect(folder.beginCleanup())
  #expect(!folder.beginCleanup())
  try folder.require([], at: directory)
  #expect(throws: Failure.self) { try folder.require([], at: directory + "2") }
  #expect(throws: Failure.self) { try folder.require([Entry(name: "peer")], at: directory) }
  let reservation = FinderReservations.name(UUID(), proof: originalHash)
  folder.displaced(directory.appendingRemote(reservation))
  #expect(throws: Failure.self) {
    try folder.require([Entry(name: reservation)], at: directory)
  }
  let busy = try #require(FinderSaveFolder(directory))
  busy.moved(directory.appendingRemote("Relatório 1.txt"), to: documentPath)
  busy.refusedPackage(at: child)
  #expect(!busy.beginCleanup())
  let s3 = try #require(FinderSaveFolder(directory))
  s3.refusedPackage(at: child)
  #expect(throws: Failure.self) { try s3.marker(at: directory) }
  s3.created(version: "version-1")
  #expect(try s3.marker(at: directory) == "version-1")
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
  let occupied = FinderLocks()
  try await occupied.closedAfterWrite(sibling, file: staged)
  let (blocked, _) = try await occupied.acquire(documentPath, nil, native: true)
  await #expect(throws: Failure.self) {
    try await occupied.beginMove(sibling, to: documentPath, header: nil, reviewing: versions)
  }
  try await occupied.release(documentPath, blocked)
  for path in [sibling, documentPath] {
    await #expect(throws: Failure.self) { try await occupied.mutation(path, nil) }
  }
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
      for path in [sibling, documentPath] {
        await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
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

@Test func finderDocumentSourceRefusalKeepsBothNamesAndExportsAtMostOnce() async throws {
  let hash = Data(SHA256.hash(data: Data()))
  let versions = FinderVersions(editing: true)
  let blank = FinderLocks.File(
    path: sibling, entry: Entry(name: try #require(sibling.remoteName)), digest: hash,
    session: 9, initial: true)
  for reason in ["omitted", "wrong", "rejected", "in-flight", "expired"] {
    let locks = FinderLocks()
    let start = reason == "expired" ? ContinuousClock.now - .seconds(601) : .now
    try await locks.remember(sibling, creation: blank, now: start)
    let (token, _) = try await locks.acquire(sibling, nil, native: true, now: start)
    let header = reason == "wrong" ? "unrelated" : nil
    let reviewing = reason == "rejected" ? nil : versions
    var update: FinderLocks.Update?
    if reason == "in-flight" {
      update = try await locks.begin(sibling, token, native: true, request: UUID())
      #expect(update != nil)
    }
    if reason == "expired" {
      // An expired record is not proof of a safe replacement. No
      // remote permission is granted by the shape of the filename.
      let move = try await locks.beginMove(
        sibling, to: documentPath, header: nil, reviewing: versions)
      #expect(move.save == nil && move.file == nil)
      await locks.cancelMove(move, failed: true)
    } else {
      if reason == "in-flight" {
        await #expect(throws: Failure.self) {
          try await locks.beginMove(sibling, to: documentPath, header: nil, reviewing: versions)
        }
        let finishing = try #require(update)
        // A failed MOVE must never take the ongoing PUT's writer lease.
        try await locks.confirm(sibling, update: finishing, result: blank.reopened)
      } else {
        do {
          _ = try await locks.beginMove(
            sibling, to: documentPath, header: header, reviewing: reviewing)
          Issue.record("Unexpected authorization for an unclaimed document")
        } catch let rejected as FinderLocks.RefusedDocument {
          #expect(rejected.failure.status == 423)
          #expect(rejected.file.emptyDocument == documentPath && rejected.file.digest == hash)
        }
        // An immediate second MOVE must not create another blank export.
        await #expect(throws: Failure.self) {
          try await locks.beginMove(sibling, to: documentPath, header: nil, reviewing: versions)
        }
      }
      try await locks.release(sibling, token)
    }
    let held = reason == "in-flight" ? [documentPath] : [sibling, documentPath]
    for path in held {
      await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
      await #expect(throws: Failure.self) {
        try await locks.beginMove(path, to: "another-name", header: nil)
      }
    }
  }
}

@Test func finderDocumentFailedConfirmationKeepsThePublishedNameReserved() async throws {
  let versions = FinderVersions(editing: true)
  let hash = Data(SHA256.hash(data: Data()))
  let file = FinderLocks.File(
    path: sibling, entry: Entry(name: try #require(sibling.remoteName)), digest: hash,
    session: 9, initial: true)
  var profile = Profile()
  profile.kind = .sftp
  profile.root = "Project"
  profile.host = "fixture.invalid"
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  for missingReceipt in [true, false] {
    let locks = FinderLocks()
    try await locks.remember(sibling, creation: file)
    let (token, _) = try await locks.acquire(sibling, nil, native: true)
    let move = try await locks.beginMove(
      sibling, to: documentPath, header: token, reviewing: versions)
    let save = try #require(move.save)
    try save.prepareEmpty(try #require(move.file), profile: profile, root: root)
    let journal = try #require(save.journal)
    if missingReceipt {
      #expect(throws: Failure.self) { try move.confirmDocument() }
      await #expect(throws: Failure.self) { try await locks.finishMove(move) }
    } else {
      try move.confirm(documentPath, entry: Entry(name: try #require(documentPath.remoteName)))
      // Make the original journal temporarily unavailable after the final
      // remote check. The caller handles the error under both reservations.
      let hidden = root.appending(path: UUID().uuidString)
      try FileManager.default.moveItem(at: journal.folder, to: hidden)
      #expect(throws: (any Error).self) { try move.confirmDocument() }
      await locks.cancelMove(move, failed: true)
      try FileManager.default.moveItem(at: hidden, to: journal.folder)
    }
    try await locks.release(sibling, token)
    for path in [documentPath, sibling] {
      await #expect(throws: Failure.self) { try await locks.mutation(path, nil) }
    }
    let pending = try PendingUpload(folder: journal.folder)
    #expect(pending.documentDestination == documentPath && pending.sealedUpload == hash)
  }
}

@Test func finderDocumentFolderRequiresVerifiedMetadataBeforeArchiving() throws {
  let folder = try #require(FinderSaveFolder(directory))
  let name = ".Mountly-metadata-" + UUID().uuidString
  let prior = Entry(name: "._Relatório 1.txt", size: Int64(body.count))
  let archived = Entry(name: name, size: prior.size)
  let peer = Entry(name: "peer")
  folder.displaced(directory.appendingRemote(name), previous: prior, digest: originalHash)
  folder.moved(directory.appendingRemote("Relatório 1.txt"), to: documentPath)
  #expect(throws: Failure.self) { try folder.require([archived], at: directory) }
  #expect(throws: Failure.self) {
    try folder.require([archived], at: directory) { _ in
      Data(SHA256.hash(data: Data("modified".utf8)))
    }
  }
  for changed in [
    [Entry](), [archived, peer], [Entry(name: name, directory: true)],
    [Entry(name: name, size: prior.size + 1)], [Entry(name: name + ".copy", size: prior.size)],
  ] {
    #expect(throws: Failure.self) {
      try folder.require(changed, at: directory) { _ in originalHash }
    }
  }
  try folder.require([archived], at: directory) { item in
    #expect(item == archived)
    return originalHash
  }
}
