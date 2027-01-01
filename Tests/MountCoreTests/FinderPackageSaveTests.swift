import Foundation
import Testing

@testable import MountCore

private let scratch = "Copies/(A Document Being Saved By Pages)"
private let source = scratch + "/New.rtfd"
private let destination = "Copies/New.rtfd"
private let textPath = source + "/TXT.rtf"

@Test func finderPackageHoldsOnlyAffectedNamesAndExpiresWithoutAClockTask() {
  let holds = FinderCheckpoints()
  let t = ContinuousClock.now
  #expect(!holds.protectsCleanup(destination))
  holds.protectPackage(destination, now: t)
  holds.protectPackage("Not a package", now: t)
  for path in [
    destination, destination + "/TXT.rtf", destination + "/Other/Peer", "Copies/._New.rtfd",
  ] {
    #expect(holds.protectsCleanup(path, now: t))
    #expect(holds.protectsCleanup(path, now: t + .seconds(599)))
    #expect(!holds.protectsCleanup(path, now: t + .seconds(601)))
    holds.protectPackage(destination, now: t)
  }
  for path in [
    "New.rtfd", "Copies", source, "Not a package", "Other/New.rtfd", "Copies/New.rtfd 2",
    "Copies/New.rtfdx/Peer",
  ] {
    #expect(!holds.protectsCleanup(path, now: t))
  }
}

@Test func finderPackageRequiresACreatedWrapperAndBoundedFlatMembers() throws {
  let proof = try #require(FinderPackageSave(source, session: 3))
  #expect(proof.target == destination)
  #expect(FinderPackageSave.proposedMember(textPath) == destination + "/TXT.rtf")
  #expect(FinderPackageSave.proposedMember(source + "/Extra/TXT.rtf") == nil)
  #expect(FinderPackageSave(destination, session: 3) == nil)
  #expect(FinderPackageSave(scratch + "/Notes.rtf", session: 3) == nil)
  let wrapper = try #require(FinderSaveFolder(scratch))
  try wrapper.prepare(proof)
  #expect(wrapper.package(at: source, session: 3) === proof)
  #expect(wrapper.package(at: source, session: 4) == nil)
  #expect(wrapper.package(at: source + "x", session: 3) == nil)
  #expect(throws: Failure.self) { try proof.begin(textPath, creating: true, replacing: nil) }
  proof.created()
  #expect(throws: Failure.self) { try proof.seal() }
  for invalid in [
    "Folder/Test", "._Fork", ".DS_Store", "item.sb-a", FinderReservations.prefix + "x",
  ] {
    #expect(throws: Failure.self) {
      try proof.begin(source + "/" + invalid, creating: true, replacing: nil)
    }
  }
  for index in 0..<FinderPackageSave.limit {
    try proof.begin(source + "/item-\(index)", creating: true, replacing: nil)
  }
  #expect(throws: Failure.self) {
    try proof.begin(source + "/extra", creating: true, replacing: nil)
  }
  #expect(throws: Failure.self) { try proof.seal() }
  proof.invalidate()
  #expect(throws: Failure.self) { try proof.begin(textPath, creating: true, replacing: nil) }
}

private func saveText(_ proof: FinderPackageSave, base: URL) throws -> (URL, FinderLocks.File) {
  let data = Data("local draft".utf8)
  let entry = Entry(name: "TXT.rtf", size: Int64(data.count))
  try proof.begin(textPath, creating: true, replacing: nil)
  let log = try Journal(
    profile: Profile(), path: textPath, size: entry.size, version: "", base: base)
  let writer = try JournalWriter(log)
  try writer.write(contentsOf: data)
  try writer.finish()
  let digest = try log.files.verifiedDigest(log.file)
  try log.beginUpload(digest)
  try log.awaitDocument(destination + "/TXT.rtf", digest: digest)
  try proof.accepted(.init(path: textPath, entry: entry, digest: digest, journal: log))
  var file = FinderLocks.File(
    path: textPath, entry: entry, digest: digest, session: 4, initial: false)
  file.origin = .created
  return (log.folder, file)
}

@Test func finderPackageAbandonmentReleasesWriterButKeepsExport() throws {
  let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let proof = try #require(FinderPackageSave(source, session: 4))
  proof.created()
  let (folder, _) = try saveText(proof, base: base)
  #expect(throws: Failure.self) { try Journal.lease(folder) }
  #expect(proof.expireIfIdle(now: .now + .seconds(50)) != nil)
  #expect(proof.expireIfIdle(now: .now + .seconds(61)) == nil)
  #expect(throws: Failure.self) { try proof.seal() }
  _ = try Journal.lease(folder)
  let pending = try PendingUpload(folder: folder)
  #expect(!pending.canRecover)
  #expect(pending.documentDestination == destination + "/TXT.rtf")
  let output = base.appending(path: "export.rtf")
  try #require(try pending.export(to: output))
  #expect(try Data(contentsOf: output) == Data("local draft".utf8))
}

@Test func finderPackageMoveReservesBothNamesUntilItsLastCheck() async throws {
  let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let proof = try #require(FinderPackageSave(source, session: 4))
  proof.created()
  let (_, file) = try saveText(proof, base: base)
  let publication = try proof.seal()
  #expect(throws: Failure.self) { try proof.seal() }
  let unrelated = FinderLocks()
  try await unrelated.closedAfterWrite(textPath, file: file)
  let ordinary = try await unrelated.beginMove(
    source, to: destination, header: nil, reviewing: FinderVersions(editing: true))
  await #expect(throws: Failure.self) {
    try await unrelated.reserveClosedMembers(publication, movingWith: ordinary)
  }
  await unrelated.cancelMove(ordinary)
  let locks = FinderLocks()
  let empty = FinderLocks.File(
    path: textPath, entry: Entry(name: "TXT.rtf", size: 0), digest: nil,
    session: 4, initial: true)
  try await locks.remember(textPath, creation: empty)
  let (key, _) = try await locks.acquire(textPath, nil, native: true)
  let upload = try await locks.begin(textPath, key, native: true, request: UUID())
  try await locks.confirm(textPath, update: try #require(upload), result: file)
  try await locks.release(textPath, key)
  let move = try await locks.beginMove(
    source, to: destination, header: nil, reviewing: FinderVersions(editing: true))
  try await locks.reserveClosedMembers(publication, movingWith: move)
  let paths = [textPath, destination + "/TXT.rtf"]
  for path in paths {
    await #expect(throws: Failure.self) { try await locks.acquire(path, nil, native: true) }
  }
  let (other, _) = try await locks.acquire("Copies/Other.rtfd/TXT.rtf", nil, native: true)
  try await locks.release("Copies/Other.rtfd/TXT.rtf", other)
  await locks.cancelMove(move, failed: true)
  for path in paths {
    let (token, _) = try await locks.acquire(path, nil, native: true)
    try await locks.release(path, token)
  }
}
