import Foundation
import Testing

@testable import MountCore

@Test func checkedDirectoryIncludesHiddenNamesAndRejectsChanges() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  let folder = root.appending(path: "entries")
  try fm.createDirectory(at: folder, withIntermediateDirectories: false)
  #expect(try CheckedDirectory(folder).verified().isEmpty)
  let names = ["Café", "abc", ".hidden", "._abc", "Nome com espaço", "🎧"]
  for name in names { try Data([1]).write(to: folder.appending(path: name)) }
  var state = stat()
  try #require(lstat(folder.path, &state) == 0)
  let original = try CheckedDirectory(folder, device: state.st_dev)
  #expect(try Set(original.verified()) == Set(names))
  #expect(throws: Failure.self) { try CheckedDirectory(folder, device: state.st_dev &+ 1) }
  try fm.moveItem(at: folder.appending(path: "abc"), to: folder.appending(path: "bbb"))
  #expect(throws: Failure.self) { try original.verified() }
  let second = try CheckedDirectory(folder)
  let other = root.appending(path: "moved")
  try fm.moveItem(at: folder, to: other)
  try fm.createSymbolicLink(at: folder, withDestinationURL: other)
  #expect(throws: Failure.self) { try second.verified() }
  #expect(throws: Failure.self) { try CheckedDirectory(folder) }
  try fm.removeItem(at: folder)
  try fm.copyItem(at: other, to: folder)
  #expect(throws: Failure.self) { try second.verified() }
}

@Test func checkedDirectoryCancellation() async throws {
  let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: folder) }
  let snapshot = try CheckedDirectory(folder)
  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try snapshot.verified()
  }
  await #expect(throws: CancellationError.self) { try await task.value }
}

@Test(arguments: [false, true]) func knownDirectoryRequiresEveryOriginalName(_ privateIndex: Bool)
  throws
{
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let names = ["α", "café", "logo~", "école", "100%25", "doc.xlsx"]
  for name in names { try Data().write(to: root.appending(path: name)) }
  var state = stat()
  try #require(lstat(root.path, &state) == 0)
  func confirm(_ expected: [String]) throws {
    try CheckedDirectory.confirm(
      root, device: state.st_dev, count: expected.count, memoryOnly: privateIndex
    ) { expected[$0] }
  }
  try confirm(names)
  try confirm(Array(names.reversed()))
  try confirm(names.map(\.decomposedStringWithCanonicalMapping))
  #expect(throws: Failure.self) { try confirm(Array(names.dropFirst())) }
  #expect(throws: Failure.self) { try confirm(names + ["extra"]) }
  #expect(throws: Failure.self) { try confirm(["other"] + names.dropFirst()) }
  #expect(throws: Failure.self) { try confirm([names[1]] + names.dropFirst()) }
}

@Test func checkedDirectoryEditingRejectsChangesToVisibleMembership() throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? fm.removeItem(at: base) }
  let folder = base.appending(path: "Work")
  try fm.createDirectory(at: folder, withIntermediateDirectories: true)
  let visible = folder.appending(path: "Visible.txt")
  let next = folder.appending(path: "Next.txt")
  let extra = folder.appending(path: "._Visible.txt")
  let hidden = folder.appending(path: ".private")
  let bytes = Data("keep".utf8)
  func skip(_ name: String) -> Bool { name.hasPrefix("._") }
  try bytes.write(to: visible)
  let initial = try CheckedDirectory(folder)
  try Data("metadata".utf8).write(to: extra)
  #expect(throws: Failure.self) { try initial.verified() }
  #expect(try initial.verifiedForReview(ignoring: skip).filter { !skip($0) } == ["Visible.txt"])
  let withMetadata = try CheckedDirectory(folder)
  try fm.removeItem(at: extra)
  #expect(throws: Failure.self) { try withMetadata.verified() }
  #expect(try withMetadata.verifiedForReview(ignoring: skip) == ["Visible.txt"])
  let added = try CheckedDirectory(folder)
  try bytes.write(to: next)
  try bytes.write(to: extra)
  #expect(throws: Failure.self) { try added.verifiedForReview(ignoring: skip) }
  let removed = try CheckedDirectory(folder)
  try fm.removeItem(at: next)
  try fm.removeItem(at: extra)
  #expect(throws: Failure.self) { try removed.verifiedForReview(ignoring: skip) }
  let renamed = try CheckedDirectory(folder)
  try fm.moveItem(at: visible, to: next)
  #expect(throws: Failure.self) { try renamed.verifiedForReview(ignoring: skip) }
  let userHidden = try CheckedDirectory(folder)
  try bytes.write(to: hidden)
  #expect(throws: Failure.self) { try userHidden.verifiedForReview(ignoring: skip) }
  let replaced = try CheckedDirectory(folder)
  let backup = base.appending(path: "Replaced")
  try fm.moveItem(at: folder, to: backup)
  try fm.copyItem(at: backup, to: folder)
  #expect(throws: Failure.self) { try replaced.verifiedForReview(ignoring: skip) }
  try fm.removeItem(at: folder)
  try fm.createSymbolicLink(at: folder, withDestinationURL: backup)
  #expect(throws: Failure.self) { try replaced.verifiedForReview(ignoring: skip) }
}
