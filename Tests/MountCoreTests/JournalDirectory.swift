import Foundation
import Testing

@testable import MountCore

private func temporaryJournalRoot() -> URL {
  FileManager.default.temporaryDirectory.appendingPathComponent(
    UUID().uuidString, isDirectory: true)
}

@Test func journalDirectoryRejectsUnexpectedNodes() throws {
  let fm = FileManager.default
  let p = Profile()
  let root = temporaryJournalRoot()
  let other = temporaryJournalRoot()
  defer {
    try? fm.removeItem(at: root)
    try? fm.removeItem(at: other)
  }
  try fm.createDirectory(at: other, withIntermediateDirectories: false)
  let dir = root.appendingPathComponent(p.id.uuidString)
  #expect(try Journal.pending(p.id, base: root).isEmpty)
  #expect(!fm.fileExists(atPath: root.path))

  func blocked() {
    #expect(throws: Failure.self) { try Journal.pending(p.id, base: root) }
    #expect(throws: Failure.self) {
      try Journal(profile: p, path: "x", size: 0, version: "", base: root)
    }
  }
  for url in [root, dir] {
    try Data("file".utf8).write(to: URL(filePath: url.path, directoryHint: .notDirectory))
    blocked()
    try fm.removeItem(at: url)
    try fm.createSymbolicLink(at: url, withDestinationURL: other)
    blocked()
    #expect(try fm.contentsOfDirectory(atPath: other.path).isEmpty)
    try fm.removeItem(at: url)
    try fm.createDirectory(at: url, withIntermediateDirectories: false)
    #expect(try Journal.pending(p.id, base: root).isEmpty)
    if geteuid() != 0 {
      try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
      defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
      blocked()
    }
  }
  let finder = dir.appendingPathComponent(".DS_Store")
  let unknown = dir.appendingPathComponent(".unfinished")
  try Data().write(to: finder)
  try fm.createDirectory(at: unknown, withIntermediateDirectories: false)
  #expect(try Journal.pending(p.id, base: root).map(\.lastPathComponent) == [".unfinished"])
  try fm.removeItem(at: finder)
  try fm.createDirectory(at: finder, withIntermediateDirectories: false)
  #expect(try Journal.pending(p.id, base: root).count == 2)
}

@Test func concurrentJournalCreationPreservesEveryEdit() async throws {
  let fm = FileManager.default
  let p = Profile()
  let root = temporaryJournalRoot()
  defer { try? fm.removeItem(at: root) }
  let count = 24
  try await withThrowingTaskGroup(of: Void.self) { group in
    for i in 0..<count {
      group.addTask {
        let path = "parallel-\(i)"
        let journal = try Journal(profile: p, path: path, size: 1, version: "", base: root)
        try Data(path.utf8).write(to: journal.file)
      }
    }
    try await group.waitForAll()
  }
  let entries = try Journal.pending(p.id, base: root)
  #expect(entries.count == count)
  let dir = root.appendingPathComponent(p.id.uuidString)
  let attrs = try fm.attributesOfItem(atPath: dir.path)
  #expect(attrs[.posixPermissions] as? Int == 0o700)
  var seen = Set<String>()
  for entry in entries {
    let record = try PendingUpload(folder: entry)
    #expect(seen.insert(record.path).inserted)
    #expect(try Data(contentsOf: record.file) == Data(record.path.utf8))
  }
}

@Test func journalRedirectIsVisibleButCannotBeReplayed() async throws {
  let fm = FileManager.default
  let root = temporaryJournalRoot()
  let foreign = temporaryJournalRoot()
  defer {
    try? fm.removeItem(at: root)
    try? fm.removeItem(at: foreign)
  }
  let p = Profile()
  let journal = try Journal(profile: p, path: "edit", size: 4, version: "", base: root)
  let bytes = Data("edit".utf8)
  try bytes.write(to: journal.file)
  try journal.beginUpload(fileDigest(journal.file))
  try fm.moveItem(at: journal.folder, to: foreign)
  try fm.createSymbolicLink(at: journal.folder, withDestinationURL: foreign)
  #expect(throws: Failure.self) { try PendingUpload(folder: journal.folder) }
  #expect(throws: Failure.self) { try journal.confirmed() }
  let page = try await PendingPage.load(id: p.id, profile: p, index: 0, base: root)
  let row = try #require(page.rows.first)
  #expect(page.total == 1)
  #expect(row.warn && !row.canSend && !row.canSavePrevious)
  #expect(row.record == nil && row.payload == nil)
  #expect(try Data(contentsOf: foreign.appending(path: "upload.data")) == bytes)
  try fm.removeItem(at: journal.folder)
  try fm.moveItem(at: foreign, to: journal.folder)
  #expect(try PendingUpload(folder: journal.folder).state == "uploading")
}
