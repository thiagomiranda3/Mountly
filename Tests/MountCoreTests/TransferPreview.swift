import Foundation
import Testing

@testable import MountCore

private func withPreviewPair(_ operation: (URL, URL) async throws -> Void) async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let a = root.appendingPathComponent("a")
  let b = root.appendingPathComponent("b")
  for url in [a, b] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
  try await operation(a, b)
}

@Test func previewClassifiesWithoutTouchingEitherSide() async throws {
  try await withPreviewPair { a, b in
    let fm = FileManager.default
    for dir in [a, b] {
      try fm.createDirectory(
        at: dir.appendingPathComponent("shared"), withIntermediateDirectories: false)
      try Data(dir.lastPathComponent.utf8).write(to: dir.appendingPathComponent("same-size"))
      try Data().write(to: dir.appendingPathComponent("empty"))
    }
    for dir in ["new/empty", "shape"] {
      try fm.createDirectory(at: a.appendingPathComponent(dir), withIntermediateDirectories: true)
    }
    try fm.createDirectory(
      at: b.appendingPathComponent("archive"), withIntermediateDirectories: false)
    for path in ["new/readme", "shared/document", "left", "longer", "file"] {
      try Data("abc".utf8).write(to: a.appendingPathComponent(path))
    }
    for path in ["archive/retained", "shape", "longer", "FILE"] {
      try Data("keep".utf8).write(to: b.appendingPathComponent(path))
    }
    try fm.createSymbolicLink(at: a.appendingPathComponent("link"), withDestinationURL: b)
    try #require(mkfifo(a.appendingPathComponent("fifo").path, 0o600) == 0)
    let before = try [a, b].map { try ComparisonFolder.localEntry($0) }
    let plan = try await TransferPreview.load(from: .local(a), to: .local(b))
    #expect(plan.files == 3 && plan.folders == 2)
    #expect(plan.bytes == 9 && plan.conflicts == 6)
    #expect(plan.unchecked == 2 && plan.preserved == 2)
    let paths = try await plan.matching(action: .create, query: "SHARED")
    #expect(paths.map { plan.items[$0].id } == ["shared/document"])
    let conflicts = try await plan.matching(action: .conflict, query: "file")
    #expect(Set(conflicts.map { plan.items[$0].id }) == ["file", "FILE"])
    #expect(try await plan.matching(action: .preserve, query: "").count == 2)
    #expect(try await plan.matching(action: nil, query: " ").count == plan.items.count)
    let created = Set(plan.items.filter { $0.action == .create }.map(\.id))
    #expect(created == ["left", "new", "new/empty", "new/readme", "shared/document"])
    let blocked = Dictionary(
      uniqueKeysWithValues: plan.items.compactMap { item in
        item.conflict.map { (item.id, $0) }
      })
    #expect(
      blocked == [
        "file": .spelling, "FILE": .spelling, "longer": .length,
        "shape": .kind, "link": .unsupported, "fifo": .unsupported,
      ])
    #expect(!plan.items.contains { $0.id == "archive/retained" })
    try await plan.revalidate()
    let reverse = try await TransferPreview.load(from: .local(b), to: .local(a))
    #expect(reverse.files == 1 && reverse.folders == 1 && reverse.bytes == 4)
    #expect(try [a, b].map { try ComparisonFolder.localEntry($0) } == before)
    #expect(try Data(contentsOf: b.appendingPathComponent("archive/retained")) == Data("keep".utf8))
  }
}

@Test(arguments: ["update", "insert", "folder", "link", "replaced", "kept"])
func previewRefusesChangedNamesAndVersions(_ change: String) async throws {
  try await withPreviewPair { a, b in
    let fm = FileManager.default
    let path = "shared/source"
    let existing = b.appendingPathComponent("shared")
    try fm.createDirectory(
      at: a.appendingPathComponent("shared"), withIntermediateDirectories: false)
    try fm.createDirectory(at: existing, withIntermediateDirectories: false)
    let origin = a.appendingPathComponent(path)
    let target = b.appendingPathComponent(path)
    try Data("original".utf8).write(to: origin)
    let before = try await TransferPreview.load(from: .local(a), to: .local(b))
    try await before.revalidate()
    switch change {
    case "update":
      let date = try origin.resourceValues(forKeys: [.contentModificationDateKey])
        .contentModificationDate
      try Data("changed!".utf8).write(to: origin)
      if let date { try fm.setAttributes([.modificationDate: date], ofItemAtPath: origin.path) }
    case "insert": try Data("other".utf8).write(to: target)
    case "folder":
      try fm.removeItem(at: existing)
      try fm.createDirectory(at: existing, withIntermediateDirectories: false)
    case "link":
      try fm.removeItem(at: existing)
      try fm.createSymbolicLink(at: existing, withDestinationURL: a)
    case "replaced":
      try fm.moveItem(at: b, to: b.deletingLastPathComponent().appendingPathComponent("old"))
      try fm.createDirectory(at: existing, withIntermediateDirectories: true)
    default: try Data().write(to: b.appendingPathComponent("added-later"))
    }
    await #expect(throws: Failure.self) { try await before.revalidate() }
    #expect(!fm.fileExists(atPath: target.path) || change == "insert")
    if change == "insert" { #expect(try Data(contentsOf: target) == Data("other".utf8)) }
  }
}

@Test func previewCancellationAndSessionChange() async throws {
  var profile = Profile()
  profile.name = "Demo"
  profile.kind = .demo
  let store = try Storage(Account(profile))
  try await withPreviewPair { _, b in
    let job = Task {
      try await TransferPreview.load(from: .remote(store, ""), to: .local(b)) { _ in
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }
    await #expect(throws: CancellationError.self) { try await job.value }
    let plan = try await TransferPreview.load(from: .remote(store, ""), to: .local(b))
    #expect(plan.files == 3 && plan.folders == 1)
    #expect(plan.bytes == Int64(Demo.hello.count + Demo.pdf.count) + (100 << 30))
    let stats = await store.statistics()
    #expect(stats.bytes == 0)
    store.resetSession()
    await #expect(throws: Failure.self) { try await plan.revalidate() }
    #expect(try FileManager.default.contentsOfDirectory(atPath: b.path).isEmpty)
  }
}
