import CryptoKit
import Foundation
import Testing

@testable import MountCore

private struct OfflineAuditFixture {
  let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let big = "Projetos/Café"
  let small = "Atas"
  let first = Data(repeating: 17, count: OriginalIntegrity.blockSize * 3 + 13)
  let second = Data("signed original".utf8)
  var original: URL { EditSession.savedFile(folder, big) }
  var table: URL { original.appendingPathExtension("blocks") }
  var other: URL { EditSession.savedFile(folder, small) }
  var inventory: OfflineInventory {
    let file = Entry(name: "Café", size: Int64(first.count))
    return OfflineInventory(
      originals: [
        "Projetos": Entry(name: "Projetos", directory: true),
        big: file, "Projetos/empty": Entry(name: "empty", size: 0),
        small: Entry(name: small, size: Int64(second.count)),
      ],
      directories: [
        .init(path: "Projetos", items: [file, Entry(name: "empty", size: 0)], bytes: 0)
      ], revisions: [:], archive: folder)
  }
  init() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    do {
      try install(first, at: original)
      try install(second, at: other)
    } catch {
      remove()
      throw error
    }
  }

  func remove() { try? FileManager.default.removeItem(at: folder) }
  func install(_ data: Data, at dest: URL) throws {
    let source = folder.appending(path: UUID().uuidString)
    try data.write(to: source)
    try OriginalIntegrity.install(
      source, as: dest, size: Int64(data.count), expected: Data(SHA256.hash(data: data)))
  }
  func changeByte(_ url: URL, at index: Int = 0) throws {
    let date = try #require(
      url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    let file = try FileHandle(forUpdating: url)
    try file.seek(toOffset: UInt64(index))
    let saved = try #require(file.read(upToCount: 1)?.first)
    try file.seek(toOffset: UInt64(index))
    try file.write(contentsOf: Data([saved ^ 1]))
    try file.close()
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
  }
}

@Test func offlineAuditTableDamageLeavesWholeDigestUntouched() throws {
  let fixture = try OfflineAuditFixture()
  defer { fixture.remove() }
  try fixture.changeByte(fixture.table, at: 32)
  let dataSize = Int64(fixture.first.count)
  #expect(try fixture.inventory.estimate(selection: nil).ready)
  #expect(
    try OriginalIntegrity.digest(fixture.original, size: dataSize, sealed: true)
      == Data(SHA256.hash(data: fixture.first)))
  let file = try FileHandle(forReadingFrom: fixture.original)
  defer { try? file.close() }
  #expect(throws: Failure.self) {
    try OriginalIntegrity.read(
      file, url: fixture.original, size: dataSize, offset: OriginalIntegrity.blockSize, count: 1,
      sealed: true)
  }
}

@Test func offlineAuditChecksOnlyTheApprovedScopeAndCountsBytes() throws {
  let fixture = try OfflineAuditFixture()
  defer { fixture.remove() }
  let inventory = fixture.inventory
  let selection: Set<String> = ["Projetos/Cafe\u{301}", "Projetos", "Projetos/empty"]
  let all = try inventory.estimate(selection: nil)
  let plan = try inventory.estimate(selection: selection)
  #expect(plan.ready && plan.storedCount == 1 && plan.storedBytes == fixture.first.count)
  #expect(
    all.ready && all.storedCount == 2
      && all.storedBytes == fixture.first.count + fixture.second.count)
  let full = try inventory.audit(selection: nil, plan: all) { _ in }
  #expect(full.files == 2 && full.bytes == all.storedBytes)
  try fixture.changeByte(fixture.other)
  var advances = [Int64]()
  let result = try inventory.audit(selection: selection, plan: plan) { advances.append($0.bytes) }
  let n = Int64(OriginalIntegrity.blockSize)
  #expect(advances == [n, 2 * n, 3 * n, 3 * n + 13])
  #expect(result.files == 1 && result.bytes == plan.storedBytes)
  #expect(throws: Failure.self) { try inventory.audit(selection: nil, plan: all) { _ in } }
  #expect(throws: Failure.self) { try inventory.audit(selection: nil, plan: plan) { _ in } }
  #expect(throws: Failure.self) { try inventory.audit(selection: [], plan: plan) { _ in } }
  let zero = try inventory.estimate(selection: ["Projetos/empty"])
  #expect(zero.ready && zero.storedBytes == 0 && zero.storedCount == 0)
  #expect(throws: Failure.self) {
    try inventory.audit(selection: ["Projetos/empty"], plan: zero) { _ in }
  }
}

private enum OriginalFault: CaseIterable {
  case original, block, tableMissing, tableShort, tableLink, fileLink, unsealed, truncated, missing,
    extraLink
}

@Test(arguments: OriginalFault.allCases)
private func offlineAuditRefusesDamagedOriginal(_ problem: OriginalFault) throws {
  let fixture = try OfflineAuditFixture()
  defer { fixture.remove() }
  let inventory = fixture.inventory
  let scope: Set<String> = [fixture.big]
  let plan = try inventory.estimate(selection: scope)
  let other = fixture.folder.appending(path: "unrelated")
  let fm = FileManager.default
  func link(_ file: URL) throws {
    try fm.moveItem(at: file, to: other)
    try fm.createSymbolicLink(at: file, withDestinationURL: other)
  }
  switch problem {
  case .original: try fixture.changeByte(fixture.original, at: fixture.first.count - 1)
  case .block: try fixture.changeByte(fixture.table, at: 32)
  case .tableMissing: try fm.removeItem(at: fixture.table)
  case .tableShort: try Data(count: 32).write(to: fixture.table)
  case .fileLink: try link(fixture.original)
  case .tableLink: try link(fixture.table)
  case .unsealed: try fixture.first.write(to: fixture.original, options: .atomic)
  case .truncated: try Data(count: 3).write(to: fixture.original)
  case .missing: try fm.removeItem(at: fixture.original)
  case .extraLink: try fm.linkItem(at: fixture.original, to: other)
  }
  let observed = try? Data(contentsOf: fixture.original)
  let blocks = try? Data(contentsOf: fixture.table)
  do {
    _ = try inventory.audit(selection: scope, plan: plan) { _ in }
    Issue.record("Damaged original passed \(problem)")
  } catch let failure as Failure {
    #expect(failure.localizedDescription.contains(fixture.big))
  }
  #expect((try? Data(contentsOf: fixture.original)) == observed)
  #expect((try? Data(contentsOf: fixture.table)) == blocks)
  #expect(try Data(contentsOf: fixture.other) == fixture.second)
}

private enum MidCheckFault: CaseIterable {
  case earlierBlock, earlierTable, replaceFile, replaceTable, truncate, renameArchive
}

@Test(arguments: MidCheckFault.allCases)
private func offlineAuditRefusesReplacementDuringReading(_ problem: MidCheckFault) throws {
  let fixture = try OfflineAuditFixture()
  defer { fixture.remove() }
  let inventory = fixture.inventory
  let scope: Set<String> = [fixture.big]
  let plan = try inventory.estimate(selection: scope)
  let moved = fixture.folder.deletingLastPathComponent().appending(path: UUID().uuidString)
  let fm = FileManager.default
  defer { try? fm.removeItem(at: moved) }
  var changed = false
  var mutationFailed = false
  #expect(throws: Failure.self) {
    try inventory.audit(selection: scope, plan: plan) { value in
      guard value.bytes == OriginalIntegrity.blockSize else { return }
      do {
        switch problem {
        case .earlierBlock: try fixture.changeByte(fixture.original)
        case .earlierTable: try fixture.changeByte(fixture.table)
        case .replaceFile, .replaceTable:
          let url = problem == .replaceFile ? fixture.original : fixture.table
          try fm.copyItem(at: url, to: moved)
          guard rename(moved.path, url.path) == 0 else { throw Failure("Test rename failed") }
        case .truncate:
          let file = try FileHandle(forWritingTo: fixture.original)
          try file.truncate(atOffset: UInt64(OriginalIntegrity.blockSize))
          try file.close()
        case .renameArchive:
          try fm.moveItem(at: fixture.folder, to: moved)
          try fm.createDirectory(at: fixture.folder, withIntermediateDirectories: false)
        }
        changed = true
      } catch {
        mutationFailed = true
        throw error
      }
    }
  }
  #expect(changed && !mutationFailed)
}

@Test func offlineAuditStopsAtBlockBoundaryAndCanStartAgain() async throws {
  let fixture = try OfflineAuditFixture()
  defer { fixture.remove() }
  let inventory = fixture.inventory
  let selection: Set<String> = [fixture.big]
  let plan = try inventory.estimate(selection: selection)
  let result = try await Task {
    var last: Int64 = 0
    do {
      _ = try inventory.audit(selection: selection, plan: plan) { value in
        last = value.bytes
        withUnsafeCurrentTask { $0?.cancel() }
      }
      return -1
    } catch is CancellationError { return Int(last) }
  }.value
  #expect(result == OriginalIntegrity.blockSize)
  #expect(try inventory.audit(selection: selection, plan: plan) { _ in }.files == 1)
}
