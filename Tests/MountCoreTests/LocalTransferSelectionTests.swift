import Foundation
import Testing

@testable import MountCore

private struct LocalItems {
  let parent = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  var source: URL { parent.appendingPathComponent("Local", isDirectory: true) }
  var child: URL { source.appendingPathComponent("Selection", isDirectory: true) }
  var file: URL { source.appendingPathComponent("Only me.txt") }
  var neighbor: URL { source.appendingPathComponent("private.txt") }
  var nested: URL { child.appendingPathComponent("Read me.pdf") }
  var link: URL { source.appendingPathComponent("not selected") }
  var records: URL { parent.appendingPathComponent("receipts") }
  let first = Data("selected".utf8)
  let second = Data("payload".utf8)
  let excluded = Data("private".utf8)
  init() throws {
    let fm = FileManager.default
    try fm.createDirectory(at: child, withIntermediateDirectories: true)
    try first.write(to: file)
    try second.write(to: nested)
    try excluded.write(to: neighbor)
    try fm.createSymbolicLink(at: link, withDestinationURL: neighbor)
  }
  func remove() { try? FileManager.default.removeItem(at: parent) }
  func pick(_ files: [URL]) async throws -> LocalTransferSelection {
    try await LocalTransferSelection.capture(files, in: LocalCopyFolder.inspect(source))
  }
  func plan(_ selection: LocalTransferSelection, to storage: Storage) async throws
    -> TransferPreview
  {
    try await TransferPreview.load(
      from: .local(selection.folder), to: .remote(storage, ""), selection: selection)
  }
  func demo() throws -> Storage {
    var p = Profile()
    p.name = "Preview"
    p.kind = .demo
    return try Storage(Account(p))
  }
}

@Test func dropSelectionRejectsPartialBatchesAndIndirectFiles() async throws {
  let f = try LocalItems()
  defer { f.remove() }
  let base = f.source.absoluteString
  let invalid = [
    base + "file?query", base + "file#fragment", base + ".", base + "..", base + "foo%2Fbar",
    base + "%00name", base + "foo%00bar", base + "bad%FF", "file://server/share/name",
    "file:relative", "https://example.invalid/f",
  ]
  for value in invalid {
    let bad = try #require(URL(string: value))
    #expect(throws: Failure.self) { try LocalTransferSelection.parent(of: [bad]) }
  }
  for urls in [
    [URL](), [f.file, f.file], [f.nested, f.file], [f.file, f.link],
    [f.file, f.source.appendingPathComponent("missing")],
    [f.file, f.source.appendingPathComponent("ONLY ME.txt")],
    (0...256).map { f.source.appendingPathComponent("\($0)") },
  ] {
    await #expect(throws: Failure.self) { _ = try await f.pick(urls) }
  }
  let max = (0..<256).map { f.source.appendingPathComponent("item-\($0)") }
  #expect(try LocalTransferSelection.parent(of: max).path == f.source.path)
  let other = try await LocalCopyFolder.inspect(f.parent)
  await #expect(throws: Failure.self) {
    _ = try await LocalTransferSelection.capture([f.file], in: other)
  }
  #expect(try Data(contentsOf: f.neighbor) == f.excluded)
}

@Test func dropSelectionRestrictsEveryReviewToSelectedRoots() async throws {
  let f = try LocalItems()
  defer { f.remove() }
  let storage = try f.demo()
  let selected = try await f.pick([f.file, f.child])
  let plan = try await f.plan(selected, to: storage)
  #expect(selected.count == 2 && plan.files == 2 && plan.folders == 1)
  #expect(Set(plan.items.map(\.id)) == ["Only me.txt", "Selection", "Selection/Read me.pdf"])
  #expect(!plan.offersS3Upload && !plan.offersDownload)
  try Data("new unrelated".utf8).write(to: f.neighbor, options: .atomic)
  try await plan.revalidate()
  try Data("arrived".utf8).write(to: f.child.appendingPathComponent("new"))
  await #expect(throws: Failure.self) { try await plan.revalidate() }
  #expect(try Data(contentsOf: f.file) == f.first)
  #expect(try Data(contentsOf: f.nested) == f.second)
}

@Test func dropSelectionChecksRootAndItemIdentityAcrossPreview() async throws {
  let f = try LocalItems()
  defer { f.remove() }
  let storage = try f.demo()
  var selected = try await f.pick([f.file])
  try f.first.write(to: f.file, options: .atomic)
  let old = selected
  await #expect(throws: Failure.self) { _ = try await f.plan(old, to: storage) }
  selected = try await f.pick([f.file])
  let plan = try await f.plan(selected, to: storage)
  let fm = FileManager.default
  let retained = f.parent.appendingPathComponent("retained")
  try fm.moveItem(at: f.source, to: retained)
  try fm.createDirectory(at: f.source, withIntermediateDirectories: false)
  try f.first.write(to: f.file)
  await #expect(throws: Failure.self) { try await plan.revalidate() }
  #expect(
    try Data(contentsOf: retained.appendingPathComponent(f.file.lastPathComponent)) == f.first)
}

@Test func dropSelectionIncludesEquivalentDestinationNamesAsConflicts() async throws {
  let f = try LocalItems()
  defer { f.remove() }
  let file = f.source.appendingPathComponent("LEIA-ME.TXT")
  try Data("test".utf8).write(to: file)
  let plan = try await f.plan(f.pick([file]), to: f.demo())
  #expect(plan.conflicts == 2 && plan.creations == 0)
  #expect(plan.items.allSatisfy { $0.conflict == .spelling })
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROP_SELECTION"] == "1"))
func dropSelectionS3Integration() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) })
  let index = try #require(fixtureProviders.firstIndex(of: .s3))
  try #require(ports.count == fixtureProviders.count)
  var p = Profile()
  p.kind = .s3
  p.host = "127.0.0.1"
  p.name = "Selection"
  p.port = ports[index]
  p.allowPlain = true
  p.readOnly = false
  p.localDisk = false
  p.bucket = "mountly-test"
  p.user = "fixture"
  p.root = "drop-check"
  let storage = try Storage(Account(p, secret: "test-only"))
  let f = try LocalItems()
  defer { f.remove() }
  let old = try await f.pick([f.file])
  let pending = try await f.plan(old, to: storage).selectS3Additions().prepare()
  try f.first.write(to: f.file, options: .atomic)
  await #expect(throws: Failure.self) {
    try await pending.send(control: DownloadControl(), recordingAt: f.records)
  }
  let selection = try await f.pick([f.child, f.file])
  let plan = try await f.plan(selection, to: storage)
  let reviewed = try await plan.selectS3Additions().prepare()
  #expect(storage.transportHealth.operations["PUT", default: 0] == 0)
  try Data("unrelated".utf8).write(to: f.neighbor, options: .atomic)
  try await reviewed.send(control: DownloadControl(), recordingAt: f.records)
  #expect(try Data(contentsOf: f.file) == f.first)
  #expect(try Data(contentsOf: f.nested) == f.second)
  #expect(try Journal.pending(p.id, base: f.records).isEmpty)
  print(
    "PASS drag selection, no writes before confirmation, replaced source refused and originals retained"
  )
  try await checkPromisedS3Selection(storage, records: f.records)
}

@Test func dropSelectionRefusesSourceChangedWhileAwaitingRemote() async throws {
  let f = try LocalItems()
  defer { f.remove() }
  let selected = try await f.pick([f.file])
  let storage = try f.demo()
  await #expect(throws: Failure.self) {
    _ = try await TransferPreview.load(
      from: .local(selected.folder), to: .remote(storage, ""), selection: selected
    ) { _ in
      try? f.second.write(to: f.file, options: .atomic)
    }
  }
  #expect(try Data(contentsOf: f.file) == f.second)
  #expect(try Data(contentsOf: f.neighbor) == f.excluded)
}
