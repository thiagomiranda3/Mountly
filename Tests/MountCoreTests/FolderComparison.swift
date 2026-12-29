import Foundation
import Testing

@testable import MountCore

@Test func localFolderComparison() async throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let a = base.appendingPathComponent("a")
  let b = base.appendingPathComponent("b")
  defer { try? fm.removeItem(at: base) }
  for dir in [a, b] {
    try fm.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try Data("same".utf8).write(to: dir.appendingPathComponent("café"))
    try Data(dir.lastPathComponent.utf8).write(to: dir.appendingPathComponent("different"))
    try Data().write(to: dir.appendingPathComponent(dir.lastPathComponent))
    try fm.createSymbolicLink(
      at: dir.appendingPathComponent("link"), withDestinationURL: dir.appendingPathComponent("café")
    )
    try #require(mkfifo(dir.appendingPathComponent("fifo").path, 0o600) == 0)
  }
  try Data("text".utf8).write(to: a.appendingPathComponent("size"))
  try Data().write(to: b.appendingPathComponent("size"))
  let diff = try await FolderComparison.load(.local(a), .local(b))
  let rows = Dictionary(uniqueKeysWithValues: diff.rows.map { ($0.id, $0) })
  #expect(rows["a"]?.state == .onlyLeft && rows["b"]?.state == .onlyRight)
  #expect(rows["size"]?.state == .different)
  #expect(rows["link"]?.canCheck == false && rows["fifo"]?.canCheck == false)
  #expect(throws: Failure.self) { try fileDigest(a.appendingPathComponent("fifo")) }
  let same = try #require(rows["café"])
  let different = try #require(rows["different"])
  #expect(same.state == .unknown && different.state == .unknown)
  #expect(try await diff.check(same) == .identical)
  #expect(try await diff.check(different) == .different)
  let sub = try #require(rows["sub"])
  let nested = try #require(diff.children(sub))
  #expect(try await FolderComparison.load(nested.0, nested.1).rows.isEmpty)
  try Data("edit".utf8).write(to: a.appendingPathComponent("café"), options: .atomic)
  await #expect(throws: Failure.self) { try await diff.check(same) }
  try fm.removeItem(at: b)
  await #expect(throws: Failure.self) { try await FolderComparison.load(.local(a), .local(b)) }
  let file = Entry(name: "duplicate", size: 3)
  #expect(throws: Failure.self) {
    try FolderComparison.merge(.local(a), .local(b), [file, file], [])
  }
}

func verifyComparison(_ client: Storage, folder: URL) async throws {
  let start = await client.statistics()
  let source = ComparisonFolder.remote(client, "Batch")
  let fresh = folder.deletingLastPathComponent().appendingPathComponent("preview")
  try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false)
  let plan = try await TransferPreview.load(from: source, to: .local(fresh))
  #expect(plan.files == 3 && plan.folders == 1)
  #expect(plan.bytes == 11 && plan.conflicts == 0)
  try await plan.revalidate()
  #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
  try FileManager.default.removeItem(at: fresh)
  let result = try await FolderComparison.load(source, .local(folder))
  #expect(await client.statistics().bytes == start.bytes)
  let file = try #require(result.rows.first { $0.id == "file" })
  #expect(file.state == .unknown)
  #expect(try await result.check(file) == .identical)
  let again = try await FolderComparison.load(source, source)
  let zero = try #require(again.rows.first { $0.id == "zero" })
  #expect(try await again.check(zero) == .identical)
  try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: fresh) }
  let kept = fresh.appendingPathComponent("file")
  try Data("other".utf8).write(to: kept)
  let contents = try await TransferPreview.load(from: source, to: .local(fresh))
  let selected = try await contents.selectAdditions()
  #expect(selected.files == 2 && selected.folders == 1 && selected.bytes == 6)
  let verified = try await selected.prepare()
  #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path) == ["file"])
  let queued = try await verified.queued()
  try await queued.copy(using: client, control: DownloadControl())
  #expect(try Data(contentsOf: kept) == Data("other".utf8))
  #expect(try Data(contentsOf: fresh.appendingPathComponent("nested/café")) == Data("second".utf8))
  #expect(try Data(contentsOf: fresh.appendingPathComponent("zero")).isEmpty)
  #expect(
    try Set(FileManager.default.contentsOfDirectory(atPath: fresh.path)) == [
      "file", "nested", "zero",
    ])
  print("PASS comparison and reviewed additions", client.profile.kind)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func incompleteComparison() async throws {
  var p = Profile()
  p.name = "Partial listing"
  p.kind = .dav
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  let complete = try Storage(Account(p))
  p.root = "incomplete"
  let incomplete = try Storage(Account(p))
  await #expect(throws: Failure.self) {
    try await FolderComparison.load(.remote(complete, ""), .remote(incomplete, ""))
  }
  await #expect(throws: Failure.self) {
    try await TransferPreview.load(from: .remote(incomplete, ""), to: .remote(complete, ""))
  }
  #expect(await incomplete.statistics().entries == 0)
  // A transient failure during a concurrent directory rename must never
  // turn into an empty directory or a list of implied deletions.
  p.root = "listing-error"
  let failed = try Storage(Account(p))
  do {
    _ = try await FolderComparison.load(.remote(complete, ""), .remote(failed, ""))
    Issue.record("A failing PROPFIND produced a comparison")
  } catch let failure as Failure {
    #expect(failure.status == 500)
  }
  await #expect(throws: Failure.self) {
    try await TransferPreview.load(from: .remote(complete, ""), to: .remote(failed, ""))
  }
  #expect(await failed.statistics().entries == 0)
  #expect(await failed.statistics().requests > 0)
  #expect(await complete.statistics().bytes == 0)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func changedDuringComparison() async throws {
  var p = Profile()
  p.name = "Changed"
  p.kind = .dav
  p.host = "127.0.0.1"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.allowPlain = true
  let second = try Storage(Account(p))
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: base, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: base) }
  let item = base.appendingPathComponent("pause")
  let pattern = Data((0...255).map(UInt8.init))
  var bytes = Data()
  for _ in 0..<16384 { bytes.append(pattern) }
  try bytes.write(to: item)
  let pair = try await FolderComparison.load(.local(base), .remote(second, ""))
  let row = try #require(pair.rows.first { $0.id == "pause" })
  let initial = second.transportHealth.requests
  let job = Task { try await pair.check(row) }
  defer { job.cancel() }
  for _ in 0..<200 {
    if second.transportHealth.requests > initial { break }
    try await Task.sleep(for: .milliseconds(5))
  }
  try #require(second.transportHealth.requests > initial)
  bytes[0] ^= 1
  try bytes.write(to: item, options: .atomic)
  await #expect(throws: Failure.self) { try await job.value }
}
