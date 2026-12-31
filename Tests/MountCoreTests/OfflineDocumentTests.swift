import Foundation
import Testing

@testable import MountCore

@Test func offlineDocumentRestoresTheThreadPolicyOnAllExits() throws {
  let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
  func policy() -> Int32 { getiopolicy_np(type, IOPOL_SCOPE_THREAD) }
  let prior = policy()
  let process = getiopolicy_np(type, IOPOL_SCOPE_PROCESS)
  let off = IOPOL_MATERIALIZE_DATALESS_FILES_OFF
  try OfflineDocument.withoutDownloads {
    #expect(policy() == off)
    try OfflineDocument.withoutDownloads { #expect(policy() == off) }
    #expect(policy() == off)
    #expect(getiopolicy_np(type, IOPOL_SCOPE_PROCESS) == process)
  }
  #expect(policy() == prior)
  #expect(throws: CancellationError.self) {
    try OfflineDocument.withoutDownloads {
      #expect(policy() == off)
      throw CancellationError()
    }
  }
  #expect(policy() == prior)
}

@Test func offlineDocumentChecksAliasPathsAndVolumeBoundaries() throws {
  let point = URL(filePath: "/private/tmp/Ângela", directoryHint: .isDirectory)
  let inputs = [
    "/tmp/A\u{0302}NGELA/file", "/private/tmp/Ângela/\u{0301}combining",
    "/System/Volumes/Data/private/tmp/Ângela/child/leaf",
  ]
  for input in inputs {
    let url = URL(filePath: input, directoryHint: .notDirectory)
    #expect(throws: Failure.self) {
      _ = try OfflineDocument.path(url, excluding: [point])
    }
  }
  let adjacent = URL(filePath: "/tmp/Ângela 2/file", directoryHint: .notDirectory)
  #expect(try OfflineDocument.path(adjacent, excluding: [point]) == "/private/tmp/Ângela 2/file")
  let literal = URL(filePath: "/tmp/item%00.txt", directoryHint: .notDirectory)
  #expect(try OfflineDocument.path(literal, excluding: []) == "/private/tmp/item%00.txt")
  for path in [
    "file://example.invalid/tmp/file", "file:///private/tmp/../item", "file:///tmp/item%00.txt",
    "file:///tmp/item%2Fpart.txt", "file:///tmp/%FF",
  ] {
    let url = try #require(URL(string: path))
    #expect(throws: Failure.self, "Unexpectedly accepted \(path)") {
      _ = try OfflineDocument.path(url, excluding: [])
    }
  }
}

@Test func offlineDocumentRefusesLinksAndParentSwaps() throws {
  let fm = FileManager.default
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let parent = root.appendingPathComponent("parent")
  let saved = root.appendingPathComponent("saved")
  let file = parent.appendingPathComponent("content")
  let alias = parent.appendingPathComponent("alias")
  try fm.createDirectory(at: parent, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  try Data("content".utf8).write(to: file)
  try fm.linkItem(at: file, to: alias)
  #expect(throws: Failure.self) {
    try OfflineDocument.read(file, excluding: []) { _, _ in Issue.record("Opened hard link") }
  }
  try fm.removeItem(at: alias)
  #expect(throws: Failure.self) {
    try OfflineDocument.read(file, excluding: []) { _, _ in
      try fm.moveItem(at: parent, to: saved)
      try fm.createSymbolicLink(at: parent, withDestinationURL: saved)
    }
  }
  #expect(throws: Failure.self) {
    try OfflineDocument.read(file, excluding: []) { _, _ in Issue.record("Followed parent link") }
  }
  #expect(try Data(contentsOf: saved.appendingPathComponent("content")) == Data("content".utf8))
}
