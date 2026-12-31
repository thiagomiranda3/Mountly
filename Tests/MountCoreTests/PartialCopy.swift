import Foundation
import Testing

@testable import MountCore

struct PartialCopyFixture {
  let root: URL
  let profile: Profile
  let destination: URL
  let entry = Entry(name: "remote", size: 12, etag: "\"version\"")
  var folder: URL { CopyCheckpoint.folder(for: destination) }
  var content: URL { folder.appendingPathComponent("content") }
  var metadata: URL { folder.appendingPathComponent("progress.plist") }
  init() throws {
    var p = Profile()
    p.name = "Partial"
    p.kind = .s3
    p.user = "fixture"
    p.host = "127.0.0.1"
    p.port = 1
    p.bucket = "test"
    profile = p
    root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    destination = root.appendingPathComponent("final")
  }
  func open() async throws -> CopyCheckpoint {
    try await CopyCheckpoint(
      profile: profile, path: entry.name, entry: entry, destination: destination)
  }
  func finish() { try? FileManager.default.removeItem(at: root) }
  func start() async throws -> CopyCheckpoint {
    let item = try await open()
    try item.append(Data("1234".utf8))
    try item.save()
    return item
  }
}

enum PartialChange: CaseIterable, Sendable {
  case directory, content, receipt, hardLink, sameFile, sameReceipt
}

@Test(arguments: PartialChange.allCases)
func partialCopyRefusesEditsWhileOpen(_ change: PartialChange) async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  let fm = FileManager.default
  let item = try await sample.start()
  let alias = sample.root.appendingPathComponent("other")
  let foreign = Data("peer".utf8)
  switch change {
  case .directory:
    try fm.moveItem(at: sample.folder, to: alias)
    try fm.copyItem(at: alias, to: sample.folder)
  case .content:
    try fm.moveItem(at: sample.content, to: alias)
    try foreign.write(to: sample.content, options: .withoutOverwriting)
  case .receipt:
    try fm.moveItem(at: sample.metadata, to: alias)
    try foreign.write(to: sample.metadata, options: .withoutOverwriting)
  case .hardLink:
    try fm.linkItem(at: sample.content, to: alias)
  case .sameFile: try foreign.write(to: sample.content)
  case .sameReceipt: try foreign.write(to: sample.metadata)
  }
  let files = try #require(fm.enumerator(at: sample.root, includingPropertiesForKeys: nil))
  var saved = [URL: Data]()
  for case let file as URL in files.allObjects {
    if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
      saved[file] = try Data(contentsOf: file)
    }
  }
  #expect(throws: Failure.self) { try item.append(Data("567".utf8)) }
  #expect(throws: Failure.self) { try item.save() }
  item.clean()
  for (url, bytes) in saved {
    #expect(
      (try? Data(contentsOf: url)) == bytes, "Changed \(url.lastPathComponent) after \(change)")
  }
  #expect(!fm.fileExists(atPath: sample.destination.path))
}

@Test(arguments: ["content", "progress.plist", "directory"])
func partialCopyRejectsReplacedFilesOnReopen(_ name: String) async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  do {
    let item = try await sample.start()
    try item.append(Data("more".utf8))
    withExtendedLifetime(item) {}
  }
  let fm = FileManager.default
  let alias = sample.root.appendingPathComponent("before")
  let target = name == "directory" ? sample.folder : sample.folder.appendingPathComponent(name)
  try fm.moveItem(at: target, to: alias)
  try fm.copyItem(at: alias, to: target)
  // Even a replacement carrying the exact same prefix and prior progress
  // is not permission to truncate bytes after that prefix.
  let record = try Data(contentsOf: sample.metadata)
  await #expect(throws: Failure.self) { _ = try await sample.open() }
  #expect(try Data(contentsOf: sample.content) == Data("1234more".utf8))
  #expect(try Data(contentsOf: sample.metadata) == record)
}

@Test(arguments: [false, true], [false, true])
func localCopyPreservesReplacedTemporary(verified: Bool, cancel: Bool) async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  var p = Profile()
  p.name = "Copy"
  p.kind = .demo
  let storage = try Storage(Account(p))
  let control = DownloadControl()
  let saved = sample.root.appendingPathComponent("before")
  let fm = FileManager.default
  do {
    try await storage.download(
      "Leia-me.txt", to: sample.destination, control: control, verifiedCopy: verified
    ) { done, total in
      guard done == total else { return }
      let fm = FileManager.default
      do {
        let file = try #require(
          fm.contentsOfDirectory(at: sample.root, includingPropertiesForKeys: nil).first)
        try fm.moveItem(at: file, to: saved)
        try Data(repeating: 90, count: Int(total)).write(to: file, options: .withoutOverwriting)
        if cancel { control.cancel() }
      } catch { Issue.record(error) }
    }
    Issue.record("Published a different file")
  } catch is CancellationError { #expect(cancel) } catch is Failure { #expect(!cancel) }
  #expect(!fm.fileExists(atPath: sample.destination.path))
  let paths = try fm.contentsOfDirectory(at: sample.root, includingPropertiesForKeys: nil)
  let foreign = try #require(paths.first { $0.pathExtension == "partial" })
  let count = try Data(contentsOf: saved).count
  #expect(try Data(contentsOf: foreign) == Data(repeating: 90, count: count))
}

/// Exercise the actual edit disk. exFAT may identify an empty file with a
/// provisional number until the first cluster is committed. Force the first
/// write and the flush into separate timestamp slots.
func verifyIncomingOnEditDisk(_ point: URL) async throws {
  let fm = FileManager.default
  let work = point.appendingPathComponent(".Mountly-" + UUID().uuidString, isDirectory: true)
  try fm.createDirectory(at: work, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: work) }
  let next = work.appendingPathComponent("incoming")
  var p = Profile()
  p.name = "Local"
  p.kind = .demo
  let storage = try Storage(Account(p))
  let stamp = try await storage.stageIncoming("Leia-me.txt", in: work)
  #expect(try CopyStamp(at: next.path) == stamp)
  #expect(try Data(contentsOf: next) == Demo.hello)
  await #expect(throws: Failure.self) {
    _ = try await storage.stageIncoming("Leia-me.txt", in: work)
  }
  #expect(try Data(contentsOf: next) == Demo.hello)

  for count in [0, 1, 128 << 10] {
    let url = work.appendingPathComponent("staged-\(count)")
    let stage = try CopyStage(exclusive: url)
    let bytes = Data(repeating: 37, count: count)
    if count > 0 { try stage.append(bytes) }
    try await Task.sleep(for: .milliseconds(30))
    try stage.file.synchronize()
    try stage.validate()
    let digest = try stage.digest(using: CopyVerification(control: DownloadControl(), sequence: 0))
    #expect(try fileDigest(url) == digest)
    #expect(try Data(contentsOf: url) == bytes)
    try fm.moveItem(at: url, to: work.appendingPathComponent("retained-\(count)"))
    try bytes.write(to: url, options: .withoutOverwriting)
    #expect(throws: Failure.self) { try stage.validate() }
    stage.removeIfUnchanged()
    #expect(try Data(contentsOf: url) == bytes)
  }
  print("PASS exFAT first cluster, zero length, delayed sync, private collision and replacements")
}

@Test(arguments: ["progress.plist", "content"])
func partialCopyRevalidatesBeforePublication(_ name: String) async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  let item = try await sample.start()
  try item.append(Data("56789012".utf8))
  try item.save()
  let fm = FileManager.default
  let url = sample.folder.appendingPathComponent(name)
  let other = sample.root.appendingPathComponent("retained")
  try fm.moveItem(at: url, to: other)
  try fm.copyItem(at: other, to: url)
  #expect(throws: Failure.self) { try item.publish(to: sample.destination) }
  #expect(!fm.fileExists(atPath: sample.destination.path))
  #expect(try Data(contentsOf: url) == Data(contentsOf: other))
}

@Test func partialCopyNeverUnlinksNewOccupantAfterPublication() async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  let item = try await sample.start()
  try item.append(Data("56789012".utf8))
  try item.save()
  try item.publish(to: sample.destination)
  let bytes = Data("another writer".utf8)
  try bytes.write(to: sample.content, options: .withoutOverwriting)
  item.clean(published: true)
  #expect(try Data(contentsOf: sample.content) == bytes)
  #expect(try Data(contentsOf: sample.destination) == Data("123456789012".utf8))
}

@Test func partialCopyPreservesUnidentifiedLegacyRecord() async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  do {
    let copy = try await sample.start()
    try copy.append(Data("more".utf8))
    withExtendedLifetime(copy) {}
  }
  let old = try Data(contentsOf: sample.metadata)
  var fields = try #require(
    PropertyListSerialization.propertyList(from: old, format: nil) as? [String: Any])
  for key in ["content", "folder", "receipt"] { fields[key] = nil }
  let legacy = try PropertyListSerialization.data(
    fromPropertyList: fields, format: .binary, options: 0)
  try legacy.write(to: sample.metadata)
  await #expect(throws: Failure.self) { _ = try await sample.open() }
  #expect(try Data(contentsOf: sample.content) == Data("1234more".utf8))
  #expect(try Data(contentsOf: sample.metadata) == legacy)
}

@Test func partialCopyReusesOnlyAnUnchangedReceipt() async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  let item = try await sample.start()
  let saved = try CopyStamp(at: sample.metadata.path)
  try item.save()
  #expect(try CopyStamp(at: sample.metadata.path) == saved)
  try item.append(Data("5".utf8))
  try item.save()
  let changed = try CopyStamp(at: sample.metadata.path)
  #expect(changed.node != saved.node)
  try item.save()
  #expect(try CopyStamp(at: sample.metadata.path) == changed)
  try Data("peer".utf8).write(to: sample.metadata)
  #expect(throws: Failure.self) { try item.save() }
  #expect(try Data(contentsOf: sample.metadata) == Data("peer".utf8))
}

@Test func partialCopyDoesNotOverwriteRacingReceipt() async throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  let item = try await sample.start()
  let folder = Darwin.open(sample.folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
  try #require(folder >= 0)
  defer { close(folder) }
  let old = try CopyProgress.read(in: folder)
  let fm = FileManager.default
  let saved = sample.root.appendingPathComponent("original")
  let peer = Data("other writer".utf8)
  #expect(throws: Failure.self) {
    try CopyProgress.write(in: folder, replacing: old) { _ in
      Data("new record".utf8)
    } validate: {
      try fm.moveItem(at: sample.metadata, to: saved)
      try peer.write(to: sample.metadata, options: .withoutOverwriting)
    }
  }
  #expect(try Data(contentsOf: saved) == old.data)
  #expect(try Data(contentsOf: sample.metadata) == peer)
  #expect(try Data(contentsOf: item.temp) == Data("1234".utf8))
  #expect(
    try fm.contentsOfDirectory(atPath: sample.folder.path).sorted() == [
      "content", "progress.plist",
    ])
}
