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

@Test func knownDirectoryRequiresEveryOriginalName() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let names = ["α", "café", "logo~", "école", "100%25", "doc.xlsx"]
  for name in names { try Data().write(to: root.appending(path: name)) }
  var state = stat()
  try #require(lstat(root.path, &state) == 0)
  func confirm(_ expected: [String]) throws {
    try CheckedDirectory.confirm(root, device: state.st_dev, count: expected.count) { expected[$0] }
  }
  try confirm(names)
  try confirm(Array(names.reversed()))
  try confirm(names.map(\.decomposedStringWithCanonicalMapping))
  #expect(throws: Failure.self) { try confirm(Array(names.dropFirst())) }
  #expect(throws: Failure.self) { try confirm(names + ["extra"]) }
  #expect(throws: Failure.self) { try confirm(["other"] + names.dropFirst()) }
  #expect(throws: Failure.self) { try confirm([names[1]] + names.dropFirst()) }
}
