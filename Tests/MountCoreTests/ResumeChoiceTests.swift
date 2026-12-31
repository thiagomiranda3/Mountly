import Foundation
import Testing

@testable import MountCore

extension PartialCopyFixture {
  fileprivate func review(_ path: String = "remote") async throws -> CopyApproval.Review {
    let storage = try Storage(Account(profile, secret: "fixture"))
    let approval = CopyApproval(
      destination, in: try await LocalCopyFolder.inspect(root), from: storage,
      generation: storage.sessionGeneration)
    let result = try await approval.reviewCheckpoint(for: path)
    #expect(await storage.statistics().requests == 0)
    return result
  }

  fileprivate func reopen(_ approval: CopyApproval, using replacement: Entry? = nil) async throws
    -> CopyCheckpoint
  {
    try await CopyCheckpoint(
      profile: profile, path: entry.name, entry: replacement ?? entry, destination: destination,
      selected: approval.folder, choice: approval.checkpoint)
  }
}

@Test func resumeChoiceReadsOnlyTheReceiptAndReleasesItsLock() async throws {
  let f = try PartialCopyFixture()
  defer { f.finish() }
  guard case .fresh(let fresh) = try await f.review() else {
    throw Failure("Expected a new copy")
  }
  #expect(!FileManager.default.fileExists(atPath: f.folder.path))
  do {
    let writer = try await f.reopen(fresh)
    try writer.append(Data("1234".utf8))
    try writer.save()
    try writer.append(Data("567".utf8))
    guard case .unavailable = try await f.review() else {
      throw Failure("Accepted a busy copy")
    }
    try writer.validate()
  }
  let before = try CopyStamp(at: f.content.path)
  guard case .partial(let approved, let saved, let size, let tail) = try await f.review() else {
    throw Failure("Expected a partial copy")
  }
  #expect(saved == 4 && size == 12 && tail == 3)
  #expect(try CopyStamp(at: f.content.path) == before)
  #expect(try Data(contentsOf: f.content) == Data("1234567".utf8))
  await #expect(throws: Failure.self) { _ = try await f.reopen(fresh) }
  #expect(try CopyStamp(at: f.content.path) == before)
  let same = try await f.reopen(approved)
  #expect(same.offset == saved)
  try same.append(Data("56789012".utf8))
  try same.save()
  try same.publish(to: f.destination, selected: approved.folder)
  same.clean(published: true)
  #expect(try Data(contentsOf: f.destination) == Data("123456789012".utf8))
  #expect(!FileManager.default.fileExists(atPath: f.folder.path))
}

private enum LateChange: CaseIterable, Sendable {
  case missing, receipt, longer, sameSize, folder, version, newCheckpoint
}

@Test(arguments: LateChange.allCases)
private func resumeChoiceNeverAdoptsLateReplacements(_ change: LateChange) async throws {
  let f = try PartialCopyFixture()
  defer { f.finish() }
  _ = try await f.start()
  guard case .partial(let approved, _, _, _) = try await f.review() else {
    throw Failure("Missing partial copy")
  }
  let moved = f.root.appending(path: "Held")
  var entry = f.entry
  let fm = FileManager.default
  switch change {
  case .missing: try fm.moveItem(at: f.folder, to: moved)
  case .receipt: try Data(contentsOf: f.metadata).write(to: f.metadata, options: .atomic)
  case .longer:
    let file = try FileHandle(forWritingTo: f.content)
    try file.seekToEnd()
    try file.write(contentsOf: Data([7]))
    try file.close()
  case .sameSize: try Data("1234".utf8).write(to: f.content, options: .atomic)
  case .folder:
    try fm.moveItem(at: f.folder, to: moved)
    try fm.copyItem(at: moved, to: f.folder)
  case .version: entry = Entry(name: f.entry.name, size: 12, etag: "\"another\"")
  case .newCheckpoint:
    let newer = try await f.open()
    try newer.append(Data("5".utf8))
    try newer.save()
  }
  let expected = try? Data(contentsOf: f.content)
  let proof = try? Data(contentsOf: f.metadata)
  await #expect(throws: Failure.self) { _ = try await f.reopen(approved, using: entry) }
  #expect((try? Data(contentsOf: f.content)) == expected)
  #expect((try? Data(contentsOf: f.metadata)) == proof)
  #expect(fm.fileExists(atPath: f.folder.path) == (change != .missing))
  #expect(!fm.fileExists(atPath: f.destination.path))
}

@Test(arguments: ["path", "hardlink", "symlink", "short", "progress", "bytes"])
func resumeChoiceRefusesUnknownsOrStopsBeforeAppending(_ fault: String) async throws {
  let f = try PartialCopyFixture()
  defer { f.finish() }
  _ = try await f.start()
  let fm = FileManager.default
  let other = f.root.appending(path: "Unrelated")
  switch fault {
  case "hardlink": try fm.linkItem(at: f.content, to: other)
  case "symlink":
    try fm.moveItem(at: f.folder, to: other)
    try fm.createSymbolicLink(at: f.folder, withDestinationURL: other)
  case "short": try Data([1]).write(to: f.content)
  case "progress": try Data([2]).write(to: f.metadata)
  case "bytes":
    let file = try FileHandle(forWritingTo: f.content)
    try file.write(contentsOf: Data("4321".utf8))
    try file.close()
  default: break
  }
  let before = try Data(contentsOf: f.content)
  let info = try Data(contentsOf: f.metadata)
  let review = try await f.review(fault == "path" ? "Remote" : "remote")
  switch review {
  case .partial(let checked, _, _, _):
    #expect(fault == "bytes")
    await #expect(throws: Failure.self) { _ = try await f.reopen(checked) }
  case .unavailable: #expect(fault != "bytes")
  case .batch: Issue.record("Unexpected batch")
  case .fresh: Issue.record("Occupied name treated as new")
  }
  #expect(try Data(contentsOf: f.content) == before)
  #expect(try Data(contentsOf: f.metadata) == info)
}
