import Foundation
import Testing

@testable import MountCore

@Test func recoveryPagesPreserveAllFolders() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  var p = Profile()
  p.name = "Page"
  p.kind = .ftp
  p.host = "127.0.0.1"
  p.user = "example"
  p.allowPlain = true
  p.readOnly = false
  if p.kind.usesFTP { p.exclusiveFTPWriter = true }
  let dir = root.appendingPathComponent(p.id.uuidString)
  let empty = try await PendingPage.load(id: p.id, profile: nil, index: Int.max, base: root)
  #expect(empty.total == 0 && empty.first == 0 && empty.last == 0 && empty.index == 0)
  let count = 2 * PendingPage.limit + 1
  var all = Set<URL>()
  for i in 0..<count {
    let job = try Journal(profile: p, path: "Folder/\(i).txt", size: 5, version: "", base: root)
    let edit = Data("local".utf8)
    try edit.write(to: job.file)
    let digest = try fileDigest(job.file)
    try job.beginUpload(digest)
    _ = try job.saveLocations(
      profile: p, path: "Folder/\(i).txt", replacing: false, content: digest)
    try job.record("unconfirmed")
    all.insert(job.folder.standardizedFileURL)
  }
  let unreadable = dir.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try fm.createDirectory(at: unreadable, withIntermediateDirectories: false)
  all.insert(unreadable.standardizedFileURL)
  var seen = Set<URL>()
  let id = p.id
  for number in 0...2 {
    let result = try await PendingPage.load(id: id, profile: p, index: number, base: root)
    #expect(result.total == count + 1 && result.index == number)
    #expect(result.first == number * PendingPage.limit + 1)
    #expect(result.last == min((number + 1) * PendingPage.limit, count + 1))
    #expect(result.rows.count == result.last - result.first + 1)
    let again = try await PendingPage.load(id: id, profile: nil, index: number, base: root)
    #expect(again.rows.map(\.id) == result.rows.map(\.id))
    #expect(again.rows.allSatisfy { !$0.canSend && !$0.canSavePrevious })
    for row in result.rows {
      #expect(seen.insert(row.id.standardizedFileURL).inserted)
      if row.id.standardizedFileURL == unreadable.standardizedFileURL {
        #expect(row.record == nil && !row.canSend && row.warn)
      } else {
        #expect(row.canSend && !row.warn && row.names?.reservation != nil)
      }
    }
  }
  #expect(seen == all)
  let last = try await PendingPage.load(id: id, profile: p, index: Int.max, base: root)
  #expect(last.index == 2)
  for row in last.rows { try fm.removeItem(at: row.id) }
  let current = try await PendingPage.load(id: id, profile: p, index: last.index, base: root)
  #expect(current.index == 1 && current.rows.count == PendingPage.limit)
  let first = try await PendingPage.load(id: id, profile: p, index: Int.min, base: root)
  #expect(first.index == 0)
  await #expect(throws: Failure.self) {
    try await PendingPage.load(id: UUID(), profile: p, index: 0, base: root)
  }
  let foreign = root.appendingPathComponent(UUID().uuidString)
  try fm.moveItem(at: dir, to: foreign)
  try fm.createSymbolicLink(at: dir, withDestinationURL: foreign)
  await #expect(throws: Failure.self) {
    try await PendingPage.load(id: id, profile: p, index: 0, base: root)
  }
}
