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

#if DEBUG
  @Test func cloudSelectionRejectsMountsBeforeFolderInspection() async throws {
    let root = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let file = root.appending(path: "Férias 100%.txt", directoryHint: .notDirectory)
    try Data("local".utf8).write(to: file, options: .withoutOverwriting)
    let other = root.deletingLastPathComponent().appending(path: root.lastPathComponent + "-2")
    for service in [CloudCopySource.Service.googleDrive, .oneDrive, .dropbox] {
      try await LocalCopyFolder.$inspecting.withValue({
        Issue.record("Asked a mounted volume for attributes")
      }) {
        do {
          _ = try await CloudCopySource.select(file, for: service, excluding: [root])
          Issue.record("Selected a virtual disk")
        } catch let error as Failure {
          #expect(error.message == OfflineDocument.mounted.message)
        }
      }
      let selected = try await LocalCopyFolder.$inspecting.withValue({
        #expect(
          getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
      }) {
        try await CloudCopySource.select(file, for: service, excluding: [other])
      }
      #expect(selected.size == 5)
      try selected.requireLocal(excluding: [other])
      #expect(throws: Failure.self) { try selected.requireLocal(excluding: [root]) }
    }
  }

  @Test func cloudSelectionRechecksTheOriginalFileAcrossFolderInspection() async throws {
    let root = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let source = root.appending(path: "file.txt")
    let saved = root.appending(path: "before.txt")
    try Data("first".utf8).write(to: source, options: .withoutOverwriting)
    try await LocalCopyFolder.$inspecting.withValue({
      try FileManager.default.moveItem(at: source, to: saved)
      try Data("other".utf8).write(to: source, options: .withoutOverwriting)
    }) {
      do {
        _ = try await CloudCopySource.select(source, for: .dropbox)
        Issue.record("Reviewed a replacement selection")
      } catch let error as Failure {
        #expect(error.status == 412)
      }
    }
    #expect(try Data(contentsOf: saved) == Data("first".utf8))
    #expect(try Data(contentsOf: source) == Data("other".utf8))
  }
#endif
