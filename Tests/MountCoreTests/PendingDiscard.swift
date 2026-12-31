import Foundation
import Testing

@testable import MountCore

private struct PendingFixture: Sendable {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let profile: Profile
  var base: URL { root.appendingPathComponent("Pending") }
  var id: UUID { profile.id }
  var moved: URL { root.appendingPathComponent("Moved") }
  init(_ provider: Provider = .s3) {
    var p = Profile()
    p.kind = provider
    p.name = "Disposition"
    p.readOnly = false
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    profile = p
  }
  func stage(partial: Bool = false) throws -> Journal {
    let item = try Journal(profile: profile, path: "local.txt", size: 5, version: "v", base: base)
    try Data("local".utf8).write(to: item.file)
    if !partial {
      let digest = try fileDigest(item.file)
      try item.beginUpload(digest)
      let names = try item.saveLocations(
        profile: profile, path: "local.txt", replacing: true, content: digest)
      if profile.kind == .s3 {
        let multipart = try #require(
          try MultipartRecord.attach(profile, path: "local.txt", file: item.file, upload: "one"))
        multipart.finish()
      } else {
        try item.recordPrevious(
          profile: profile, transaction: names.transaction, edit: digest, size: 5, digest: digest)
      }
      try item.record("unconfirmed")
    }
    return item
  }
  func row() async throws -> PendingPage.Row {
    let page = try await PendingPage.load(id: id, profile: profile, index: 0, base: base)
    return try #require(page.rows.first)
  }
  func move(_ row: PendingPage.Row) async throws {
    try await row.moveRecord(profile: id, base: base) { folder in
      dispatchPrecondition(condition: .onQueue(RecoveryIO.files))
      try FileManager.default.moveItem(at: folder, to: moved)
    }
  }
  func refuse(_ row: PendingPage.Row) async {
    await #expect(throws: (any Error).self) { try await move(row) }
    #expect(!FileManager.default.fileExists(atPath: moved.path))
    #expect(FileManager.default.fileExists(atPath: row.id.path))
  }
  func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: [Provider.s3, .dav, .sftp, .ftp, .ftps, .implicitFTPS], [true, false])
func pendingDiscardRespectsActiveWritersAndRetainsOtherFolders(
  provider: Provider, partial: Bool
) async throws {
  let f = PendingFixture(provider)
  defer { f.cleanup() }
  var owner: Journal? = try f.stage(partial: partial)
  let row = try await f.row()
  #expect(row.canDiscard)
  #expect(row.id.standardizedFileURL.path == owner?.folder.standardizedFileURL.path)
  let another = try f.stage(partial: true)
  await f.refuse(row)
  withExtendedLifetime(owner) {}
  #expect(try Data(contentsOf: another.file) == Data("local".utf8))
  owner = nil
  try await f.move(row)
  let saved = f.moved.appendingPathComponent("upload.data")
  #expect(try Data(contentsOf: saved) == Data("local".utf8))
  #expect(try Data(contentsOf: another.file) == Data("local".utf8))
  #expect(try Journal.pending(f.id, base: f.base).count == 1)
}

@Test(arguments: [
  "rewrite", "replace", "database", "folder", "parent", "root", "link", "extra", "receipt",
  "missing", "redirect",
])
func pendingDiscardRejectsChangesAfterPresentation(_ kind: String) async throws {
  let fm = FileManager.default
  let f = PendingFixture(.ftp)
  defer { f.cleanup() }
  _ = try f.stage(partial: kind == "rewrite")
  let row = try await f.row()
  let record = try #require(row.record)
  let file = record.file
  let backup = f.root.appendingPathComponent("Saved")
  let directory = row.id
  let parent = directory.deletingLastPathComponent()
  #expect(row.canDiscard)
  switch kind {
  case "rewrite":
    let props = try fm.attributesOfItem(atPath: file.path)
    let time = try #require(props[.modificationDate] as? Date)
    let handle = try FileHandle(forWritingTo: file)
    try handle.write(contentsOf: Data("other".utf8))
    try handle.close()
    try fm.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
  case "replace", "database", "receipt":
    let target =
      kind == "replace"
      ? file
      : directory.appendingPathComponent(kind == "database" ? "journal.sqlite" : "locations.plist")
    try fm.moveItem(at: target, to: backup)
    try fm.copyItem(at: backup, to: target)
  case "folder", "parent", "root":
    let target = kind == "folder" ? directory : (kind == "parent" ? parent : f.base)
    try fm.moveItem(at: target, to: backup)
    try fm.createDirectory(at: target, withIntermediateDirectories: false)
    for child in try fm.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil) {
      try fm.moveItem(at: child, to: target.appendingPathComponent(child.lastPathComponent))
    }
  case "link": try fm.linkItem(at: file, to: backup)
  case "extra": try Data("unrelated".utf8).write(to: directory.appendingPathComponent(".hidden"))
  case "missing": try fm.moveItem(at: file, to: backup)
  case "redirect":
    try fm.moveItem(at: file, to: backup)
    try fm.createSymbolicLink(at: file, withDestinationURL: backup)
  default: Issue.record("invalid scenario")
  }
  // This equality used to suffice for discarding the entire directory.
  #expect(try PendingUpload(folder: directory) == record)
  await f.refuse(row)
  if kind == "rewrite" { #expect(try Data(contentsOf: file) == Data("other".utf8)) }
  if ["link", "extra", "missing", "redirect"].contains(kind) {
    let refreshed = try await f.row()
    #expect(refreshed.record == record && !refreshed.canDiscard)
  }
}

@Test func pendingDiscardRejectsCorruptPayloadAndWrongProfile() async throws {
  let f = PendingFixture()
  defer { f.cleanup() }
  let file = try f.stage().file
  let live = try await f.row()
  await #expect(throws: (any Error).self) {
    try await live.moveRecord(profile: UUID(), base: f.base) { _ in
      Issue.record("different profile")
    }
  }
  await #expect(throws: (any Error).self) {
    try await live.moveRecord(profile: f.id, base: f.root) { _ in Issue.record("different root") }
  }
  try Data("other".utf8).write(to: file)
  let changed = try await f.row()
  await f.refuse(changed)
  #expect(try Data(contentsOf: file) == Data("other".utf8))
}

@Test func pendingDiscardReleasesBothLeasesAfterFailedMove() async throws {
  let f = PendingFixture(.sftp)
  defer { f.cleanup() }
  _ = try f.stage()
  let row = try await f.row()
  do {
    try await row.moveRecord(profile: f.id, base: f.base) { folder in
      #expect(throws: Failure.self) { try Journal.lease(folder) }
      #expect(MultipartRecord.lock(folder.appendingPathComponent("upload.data")) == nil)
      #expect(throws: Failure.self) { try ClaimWitness(folder: folder, create: false) }
      throw POSIXError(.EIO)
    }
    Issue.record("failure lost")
  } catch let error as POSIXError { #expect(error.code == .EIO) }
  let claim = try ClaimWitness(folder: row.id, create: false)
  await f.refuse(row)
  claim.finishReview()
  let multipart = try #require(MultipartRecord.lock(row.id.appendingPathComponent("upload.data")))
  await f.refuse(row)
  multipart.finish()
  try await f.move(row)
}

/// Start measuring only once the other operation has actually requested the
/// resource. Under load, resuming the test driver can outlast a disk access.
struct StalledIO: Sendable {
  private let requested = DispatchSemaphore(value: 0)
  private let opened = DispatchSemaphore(value: 0)

  func hold() -> Bool {
    guard requested.wait(timeout: .now() + 30) == .success else {
      Issue.record("The test driver never started the competing request")
      return false
    }
    return opened.wait(timeout: .now() + 6) == .success
  }

  func request() { requested.signal() }
  func release() {
    requested.signal()
    opened.signal()
  }
}

@MainActor @Test func recoveryQueueKeepsCancellationAndMetadataIndependent() async throws {
  let f = PendingFixture()
  defer { f.cleanup() }
  _ = try f.stage()
  let row = try await f.row()
  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    try await f.move(row)
  }
  await #expect(throws: CancellationError.self) { try await task.value }
  #expect(await Journal.canOpenFolder(f.id, base: f.base))
  #expect(await !Journal.canOpenFolder(UUID(), base: f.base))
  let gate = StalledIO()
  let (started, signal) = AsyncStream<Void>.makeStream()
  let driver = DispatchQueue(label: "Test.recovery.metadata", qos: .userInitiated)
  let held = Task(executorPreference: driver) {
    try await RecoveryIO.perform(for: f.id) {
      dispatchPrecondition(condition: .onQueue(RecoveryIO.files))
      signal.yield()
      signal.finish()
      return gate.hold()
    }
  }
  defer { gate.release() }
  var waiting = started.makeAsyncIterator()
  _ = await waiting.next(isolation: MainActor.shared)
  let observed = try await Task(executorPreference: driver) {
    gate.request()
    let result = try await f.row()
    gate.release()
    return result
  }.value
  #expect(observed.id == row.id)
  #expect(try await held.value)
  try await f.move(row)
}

@Test func pendingDiscardLimitsUnexpectedDirectoryInventory() async throws {
  let f = PendingFixture()
  defer { f.cleanup() }
  _ = try f.stage()
  let row = try await f.row()
  for i in 0..<24 {
    try Data("unrelated".utf8).write(to: row.id.appendingPathComponent(".keep-\(i)"))
  }
  await f.refuse(row)
  let next = try await f.row()
  #expect(next.record == row.record && !next.canDiscard)
  #expect(throws: Failure.self) { try CheckedDirectory(row.id, maxEntries: 8) }
  let remaining = try CheckedDirectory(row.id).verified()
  #expect(remaining.filter { $0.hasPrefix(".keep-") }.count == 24)
}
