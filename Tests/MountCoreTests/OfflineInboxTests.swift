import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

private struct InboxLab: Sendable {
  let profile: Profile
  let temp: URL
  let base: URL
  let disk: URL
  let anchor: CopyNode
  let list: SavedOfflineSelection
  var receive: URL { disk.appending(path: OfflineInbox.name) }
  var archive: URL { disk.appending(path: "Originals") }
  var staging: URL { disk.appending(path: "ListStaging") }
  static let path = "Docs/Ação.txt"
  static let sample = Data(repeating: 0x45, count: (1 << 19) + 117)
  static let original = Entry(name: "Ação.txt", size: Int64(sample.count), etag: "\"before\"")
  static let changed = Entry(name: "Ação.txt", size: Int64(sample.count), etag: "\"after\"")
  static let small = Entry(name: "B", size: 1, etag: "\"after-2\"")
  init() throws {
    var p = Profile()
    p.kind = .dav
    p.host = "example.invalid"
    profile = p
    temp = URL.temporaryDirectory.appending(path: UUID().uuidString)
    base = temp.appending(path: "Disks")
    disk = base.appendingPathComponent(p.id.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: disk.appending(path: "Originals"),
      withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    anchor = try SelectedDirectory(disk).node
    let lists = OfflineSelectionStore(
      directory: disk, anchor: anchor, profile: p.id,
      target: EditSession.diskTarget(p))
    list = try lists.save(
      name: "Equipe", paths: [Self.path, "B"],
      originals: [
        "Docs": Entry(name: "Docs", directory: true), Self.path: Self.original,
        "B": Entry(name: "B", size: 8, etag: "\"before-2\""),
      ])
  }

  func clean() { try? FileManager.default.removeItem(at: temp) }

  func prepare() throws -> OfflineInbox.Pending {
    let workspace = try OfflinePreload.Workspace(folder: staging, archive: archive, anchor: anchor)
    var plan = OfflinePreload()
    plan.include(Self.path, entry: Self.changed)
    plan.include("B", entry: Self.small)
    let staged = try plan.items.map { request in
      try OfflinePreload.stage(request, in: workspace.folder) { handle in
        let bytes = request.path == Self.path ? Self.sample : Data([11])
        try handle.write(contentsOf: bytes)
        return Data(SHA256.hash(data: bytes))
      }
    }
    return try OfflineInbox.prepare(
      in: workspace, profile: profile, anchor: anchor,
      item: list, plan: plan, files: staged)
  }
  func finish() async throws -> OfflineInbox {
    let batch = try prepare()
    defer { batch.workspace.discard() }
    try batch.publish {}
    return try #require(try await OfflineInbox.read(profile, in: base))
  }
}

@Test func offlineInboxPublishesAWholeSetAndExportsWithoutOpeningTheDisk() async throws {
  let lab = try InboxLab()
  defer { lab.clean() }
  let manager = FileManager.default
  let original = EditSession.savedFile(lab.archive, InboxLab.path)
  let shadow = lab.disk.appending(path: "writes.shadow")
  try Data([42]).write(to: original)
  try Data([57]).write(to: shadow)
  let batch = try lab.prepare()
  #expect(try await OfflineInbox.read(lab.profile, in: lab.base) == nil)
  try batch.publish {}
  batch.workspace.discard()
  let box = try #require(try await OfflineInbox.read(lab.profile, in: lab.base))
  #expect(try OfflineInbox.occupied(in: lab.disk, anchor: lab.anchor))
  #expect(box.label == "Equipe" && box.paths == ["B", InboxLab.path])
  #expect(box.count == 2 && box.bytes == InboxLab.sample.count + 1)
  var other = lab.profile
  other.root = "elsewhere"
  #expect(!box.matches(other))
  await #expect(throws: Failure.self) { _ = try await OfflineInbox.read(other, in: lab.base) }
  let destination = lab.temp.appending(path: "Output")
  let parent = try await LocalCopyFolder.inspect(lab.temp)
  try await box.save(to: destination, in: parent, control: DownloadControl()) { _, _ in }
  #expect(try Data(contentsOf: destination.appending(path: InboxLab.path)) == InboxLab.sample)
  #expect(try Data(contentsOf: destination.appending(path: "B")) == Data([11]))
  await #expect(throws: (any Error).self) {
    try await box.save(to: destination, in: parent, control: DownloadControl()) { _, _ in }
  }
  let retired = lab.temp.appending(path: "Moved")
  try await box.retire { try FileManager.default.moveItem(at: $0, to: retired) }
  #expect(!manager.fileExists(atPath: lab.receive.path))
  #expect(try Data(contentsOf: original) == Data([42]))
  #expect(try Data(contentsOf: shadow) == Data([57]))
  let next = try await lab.finish()
  #expect(next.id != box.id)
  await #expect(throws: Failure.self) {
    try await box.retire { _ in Issue.record("Moved another batch") }
  }
  #expect(try await OfflineInbox.read(lab.profile, in: lab.base)?.id == next.id)
}

@Test func offlineInboxRefusesLateCancellationCollisionAndChangedStaging() async throws {
  let lab = try InboxLab()
  defer { lab.clean() }
  let batch = try lab.prepare()
  #expect(throws: CancellationError.self) {
    try batch.publish { throw CancellationError() }
  }
  #expect(try await OfflineInbox.read(lab.profile, in: lab.base) == nil)
  let manager = FileManager.default
  try manager.createSymbolicLink(at: lab.receive, withDestinationURL: lab.archive)
  #expect(try OfflineInbox.occupied(in: lab.disk, anchor: lab.anchor))
  #expect(throws: Failure.self) { try batch.publish {} }
  await #expect(throws: Failure.self) { _ = try await OfflineInbox.read(lab.profile, in: lab.base) }
  try manager.removeItem(at: lab.receive)
  let unrelated = lab.staging.appending(path: "unrelated")
  try Data([11]).write(to: unrelated, options: .withoutOverwriting)
  #expect(throws: Failure.self) { try batch.publish {} }
  #expect(try Data(contentsOf: unrelated) == Data([11]))
  try manager.removeItem(at: unrelated)
  try Data([9]).write(to: EditSession.savedFile(lab.staging, "B"), options: .atomic)
  #expect(throws: Failure.self) { try batch.publish {} }
  batch.workspace.discard(batch.files, manifest: batch.manifest)
  ListStaging.recover(lab.staging, anchor: lab.anchor)
  #expect(try Data(contentsOf: EditSession.savedFile(lab.staging, "B")) == Data([9]))
  #expect(try manager.contentsOfDirectory(atPath: lab.archive.path).isEmpty)
  #expect(!manager.fileExists(atPath: lab.receive.path))
}

@Test(arguments: ["short", "blocks", "newSeal", "manifest", "extra"])
func offlineInboxProtectsTheReviewedBytes(_ fault: String) async throws {
  let lab = try InboxLab()
  defer { lab.clean() }
  let box = try await lab.finish()
  let manager = FileManager.default
  let saved = EditSession.savedFile(lab.receive, InboxLab.path)
  switch fault {
  case "short": try Data([1]).write(to: saved)
  case "blocks": try Data([1]).write(to: saved.appendingPathExtension("blocks"))
  case "newSeal":
    try manager.moveItem(at: saved, to: lab.temp.appending(path: "old"))
    try manager.moveItem(
      at: saved.appendingPathExtension("blocks"), to: lab.temp.appending(path: "old.blocks"))
    let source = lab.temp.appending(path: "different")
    let replacement = Data(repeating: 37, count: InboxLab.sample.count)
    try replacement.write(to: source)
    try OriginalIntegrity.install(
      source, as: saved, size: Int64(replacement.count),
      expected: Data(SHA256.hash(data: replacement)))
  case "manifest":
    try Data([0]).write(to: lab.receive.appending(path: OfflineInbox.index))
  default: try Data([7]).write(to: lab.receive.appending(path: "Other"))
  }
  if fault != "extra" {
    let destination = lab.temp.appending(path: "Output")
    let parent = try await LocalCopyFolder.inspect(lab.temp)
    await #expect(throws: (any Error).self) {
      try await box.save(to: destination, in: parent, control: DownloadControl()) { _, _ in }
    }
    #expect(!manager.fileExists(atPath: destination.path))
  }
  await #expect(throws: (any Error).self) {
    try await box.retire { _ in Issue.record("Moved uncertain data") }
  }
  #expect(manager.fileExists(atPath: saved.path))
}

@Test(arguments: [false, true])
func offlineInboxReopensOnlyTheReviewedBatchOnResume(_ replace: Bool) async throws {
  let lab = try InboxLab()
  defer { lab.clean() }
  let box = try await lab.finish()
  let destination = lab.temp.appending(path: "Incoming")
  let parent = try await LocalCopyFolder.inspect(lab.temp)
  let paused = Mutex(false)
  try await withPausedOriginal(profile: lab.profile.id) { control, pause in
    try await box.save(to: destination, in: parent, control: control) { completed, _ in
      if completed > 1,
        paused.withLock({ flag in
          let stop = !flag
          flag = true
          return stop
        })
      {
        pause()
      }
    }
  } check: { control, job in
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    if replace {
      try await box.retire {
        try FileManager.default.moveItem(at: $0, to: lab.temp.appending(path: "Moved"))
      }
      _ = try await lab.finish()
      control.resume()
      await #expect(throws: (any Error).self) { try await job.value }
      #expect(!FileManager.default.fileExists(atPath: destination.path))
    } else {
      control.resume()
      try await job.value
      #expect(try Data(contentsOf: destination.appending(path: InboxLab.path)) == InboxLab.sample)
    }
  }
}

@Test func offlineInboxRechecksExactVersionsIncludingParentSpelling() throws {
  let first = InboxLab.changed
  let second = InboxLab.small
  func plan(_ path: String = InboxLab.path, _ remote: Entry = first) -> OfflinePreload {
    var value = OfflinePreload()
    value.include("B", entry: second)
    value.include(path, entry: remote)
    return value
  }
  var expected = OfflinePreload()
  expected.include(InboxLab.path, entry: first)
  expected.include("B", entry: second)
  try expected.requireSameChanges(plan())
  var different = first
  different.modified = Date(timeIntervalSince1970: 42)
  #expect(throws: Failure.self) { try expected.requireSameChanges(plan(InboxLab.path, different)) }
  different = first
  different.etag = "\"new\""
  #expect(throws: Failure.self) { try expected.requireSameChanges(plan(InboxLab.path, different)) }
  var broadened = plan()
  broadened.requireReview()
  #expect(throws: Failure.self) { try expected.requireSameChanges(broadened) }
  #expect(throws: Failure.self) { try expected.requireSameChanges(nil) }
  #expect(throws: Failure.self) { try expected.requireSameChanges(plan("docs/Ação.txt")) }
  #expect(throws: Failure.self) {
    try expected.requireSameChanges(plan(InboxLab.path.decomposedStringWithCanonicalMapping))
  }
}
