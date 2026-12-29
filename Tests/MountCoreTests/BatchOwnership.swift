import Foundation
import Testing

@testable import MountCore

private struct BatchFixture {
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  let manager = FileManager.default
  var destination: URL { base.appendingPathComponent("Download") }
  var root: URL { FolderCopy.staging(destination) }
  var tree: URL { root.appendingPathComponent("contents") }
  var receipt: URL { root.appendingPathComponent("progress") }
  var retained: URL { base.appendingPathComponent("retained") }
  var plan: FolderSnapshot
  init(nested: Bool = false) throws {
    try manager.createDirectory(at: base, withIntermediateDirectories: false)
    plan = FolderSnapshot()
    plan.identity = Data(repeating: 81, count: 32)
    if nested { plan.directories.append("sub") }
    let entry = Entry(name: "data", size: 1, etag: "\"unit\"")
    plan.files.append(.init(relative: nested ? "sub/data" : "data", entry: entry))
  }
  func open() throws -> FolderCopy { try FolderCopy(destination, plan: plan) }
  func finish() { try? manager.removeItem(at: base) }
  func replace(_ url: URL) throws {
    try manager.moveItem(at: url, to: retained)
    try manager.copyItem(at: retained, to: url)
  }
}

enum BatchEdit: CaseIterable {
  case root, tree, progress, hardLink, inPlace
}

@Test(arguments: BatchEdit.allCases)
func folderRefusesMovedOrChangedWorkspace(_ change: BatchEdit) throws {
  let sample = try BatchFixture()
  defer { sample.finish() }
  let batch = try sample.open()
  let fm = sample.manager
  switch change {
  case .root: try sample.replace(sample.root)
  case .tree: try sample.replace(sample.tree)
  case .progress: try sample.replace(sample.receipt)
  case .hardLink: try fm.linkItem(at: sample.receipt, to: sample.retained)
  case .inPlace: try Data("other writer".utf8).write(to: sample.receipt)
  }
  let before = try Data(contentsOf: sample.receipt)
  let movedLog: URL? =
    switch change {
    case .progress, .hardLink: sample.retained
    case .root: sample.retained.appendingPathComponent("progress")
    default: nil
    }
  #expect(throws: Failure.self) { try batch.proof(0) }
  #expect(throws: Failure.self) { try batch.record(0, Data(repeating: 83, count: 32)) }
  #expect(throws: Failure.self) { try batch.flush() }
  #expect(throws: Failure.self) { try batch.retire() }
  #expect((try? Data(contentsOf: sample.receipt)) == before)
  if let movedLog { #expect((try? Data(contentsOf: movedLog)) == before) }
  #expect(fm.fileExists(atPath: sample.tree.path))
}

@Test(arguments: ["root", "tree", "sub", "progress"])
func folderRequiresOriginalWorkspaceOnResume(_ name: String) throws {
  let sample = try BatchFixture(nested: true)
  defer { sample.finish() }
  do {
    let batch = try sample.open()
    try batch.record(0, Data(repeating: 9, count: 32))
    try batch.flush()
  }
  let target =
    switch name {
    case "root": sample.root
    case "tree": sample.tree
    case "sub": sample.tree.appendingPathComponent("sub")
    default: sample.receipt
    }
  try sample.replace(target)
  let original = try Data(contentsOf: sample.receipt)
  #expect(throws: Failure.self) { try sample.open() }
  #expect(try Data(contentsOf: sample.receipt) == original)
  #expect(sample.manager.fileExists(atPath: sample.retained.path))
}

@Test func folderRefusesInvalidAndOverlappingReceipts() throws {
  let sample = try BatchFixture()
  defer { sample.finish() }
  let batch = try sample.open()
  let value = Data(repeating: 83, count: 32)
  try batch.record(0, value)
  let before = try Data(contentsOf: sample.receipt)
  #expect(throws: Failure.self) { try batch.record(0, Data(repeating: 9, count: 32)) }
  #expect(throws: Failure.self) { try batch.record(1, value) }
  #expect(throws: Failure.self) { try batch.proof(1) }
  #expect(try batch.proof(0) == value)
  #expect(try Data(contentsOf: sample.receipt) == before)
}

@Test func folderPublicationRequiresOriginalDestination() async throws {
  let sample = try BatchFixture()
  defer { sample.finish() }
  var plan = sample.plan
  plan.files = []
  let batch = try FolderCopy(sample.destination, plan: plan)
  await #expect(throws: Failure.self) {
    try await batch.publish(sample.retained, review: {}, ready: { true })
  }
  #expect(!sample.manager.fileExists(atPath: sample.retained.path))
  #expect(sample.manager.fileExists(atPath: sample.tree.path))
}

@Test func folderPreservesUnexpectedWorkspaceFiles() throws {
  let sample = try BatchFixture()
  defer { sample.finish() }
  let batch = try sample.open()
  try batch.record(0, Data(repeating: 81, count: 32))
  let other = batch.root.appendingPathComponent("manual")
  let data = Data("keep me".utf8)
  try data.write(to: other)
  #expect(throws: Failure.self) { try batch.retire() }
  #expect(try Data(contentsOf: other) == data)
  #expect(sample.manager.fileExists(atPath: sample.tree.path))
  #expect(sample.manager.fileExists(atPath: sample.receipt.path))
}

@Test(arguments: ["redirect", "replace", "racingWriter"])
func folderRequiresTheVerifiedParentOnFilePublication(_ change: String) throws {
  let sample = try BatchFixture(nested: true)
  defer { sample.finish() }
  let batch = try sample.open()
  let target = try batch.target("sub/data")
  let incoming = try CopyStage(in: sample.root)
  let bytes = Data([1])
  try incoming.append(bytes)
  let destination = change == "redirect" ? sample.retained : target.url
  if change == "replace" {
    try sample.replace(sample.tree.appendingPathComponent("sub"))
  } else if change == "racingWriter" {
    try Data([99]).write(to: destination, options: .withoutOverwriting)
  }
  #expect(throws: Failure.self) {
    try incoming.publish(to: destination, size: 1, target: target)
  }
  #expect(try Data(contentsOf: incoming.url) == bytes)
  if change == "racingWriter" {
    #expect(try Data(contentsOf: destination) == Data([99]))
  } else {
    #expect(!sample.manager.fileExists(atPath: destination.path))
    #expect(!sample.manager.fileExists(atPath: target.url.path))
    #expect(!sample.manager.fileExists(atPath: sample.retained.appendingPathComponent("data").path))
  }
}
