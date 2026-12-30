import Foundation
import Testing

@testable import MountCore

private struct SearchFolder {
  let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
  var root: URL { base.appending(path: "Arquivos") }
  var subfolder: URL { root.appending(path: "São Paulo") }

  init() throws {
    try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
  }
  func location() throws -> EditSearchLocation {
    var state = stat()
    try #require(lstat(root.path, &state) == 0)
    return try EditSearchLocation(root: root, owner: UUID(), device: state.st_dev)
  }
  func remove() { try? FileManager.default.removeItem(at: base) }
}

@Test func editSearchReflectsLocalNamesAndIgnoresHelpersAndLinks() throws {
  let f = try SearchFolder()
  defer { f.remove() }
  let fm = FileManager.default
  let disk = try f.location()
  let original = f.subfolder.appending(path: "Edição.PDF")
  let renamed = f.subfolder.appending(path: "Revisão.pdf")
  let payload = Data("draft".utf8)
  try payload.write(to: original)
  try payload.write(to: f.root.appending(path: ".env"))
  for helper in [".DS_Store", "._Edição.PDF", ".~lock.Edição.PDF#"] {
    try payload.write(to: f.subfolder.appending(path: helper))
  }
  let other = f.base.appending(path: "other.pdf")
  try payload.write(to: other)
  try fm.createSymbolicLink(at: f.root.appending(path: "link.pdf"), withDestinationURL: other)
  try fm.createSymbolicLink(at: f.root.appending(path: "cycle"), withDestinationURL: f.root)
  try fm.createSymbolicLink(at: f.root.appending(path: "alias"), withDestinationURL: f.base)
  let result = try disk.search("sao paulo/edicao")
  try #require(result.rows.count == 1)
  let hit = result.rows[0]
  #expect(hit.path == "São Paulo/Edição.PDF")
  #expect(!hit.directory && hit.size == payload.count)
  #expect(try disk.resolve(hit).path == original.path)
  #expect(try disk.search(".PDf").rows.map(\.id) == [hit.id])
  #expect(try disk.search(".env").rows.count == 1)
  #expect(try disk.search("ds_store").rows.isEmpty)
  let folder = try #require(try disk.search("Sao").rows.first)
  #expect(folder.directory)
  #expect(try disk.resolve(folder).path == f.subfolder.path)
  #expect(throws: Failure.self) { _ = try f.location().resolve(hit) }
  try fm.moveItem(at: original, to: renamed)
  #expect(throws: Failure.self) { _ = try disk.resolve(hit) }
  #expect(try disk.search("edicao").rows.isEmpty)
  let fresh = try #require(try disk.search("/Sao Paulo/revisao").rows.first)
  #expect(try disk.resolve(fresh).path == renamed.path)
  #expect(try Data(contentsOf: renamed) == payload)
  try Data("other".utf8).write(to: renamed, options: .atomic)
  #expect(throws: Failure.self) { _ = try disk.resolve(fresh) }
  try fm.removeItem(at: renamed)
  #expect(try disk.search("pdf").rows.isEmpty)
  #expect(try Data(contentsOf: other) == payload)
}

@Test func editSearchRejectsReplacedRootOrIntermediateLinkEvenToSameFile() throws {
  let f = try SearchFolder()
  defer { f.remove() }
  let disk = try f.location()
  let fm = FileManager.default
  let actual = f.base.appending(path: "Moved")
  let data = Data("local".utf8)
  try data.write(to: f.subfolder.appending(path: "Document"))
  let hit = try #require(try disk.search("Doc").rows.first)
  try fm.moveItem(at: f.subfolder, to: actual)
  try fm.createSymbolicLink(at: f.subfolder, withDestinationURL: actual)
  #expect(throws: Failure.self) { _ = try disk.resolve(hit) }
  #expect(try disk.search("Doc").rows.isEmpty)
  try fm.moveItem(at: f.root, to: f.base.appending(path: "Detached"))
  try fm.createDirectory(at: f.root, withIntermediateDirectories: false)
  #expect(throws: Failure.self) { _ = try disk.search("Doc") }
  #expect(throws: Failure.self) { _ = try disk.resolve(hit) }
  #expect(try Data(contentsOf: actual.appending(path: "Document")) == data)
}

@Test func editSearchRejectsCaseOnlyRenameOfContainingFolder() throws {
  let f = try SearchFolder()
  defer { f.remove() }
  let disk = try f.location()
  try Data("test".utf8).write(to: f.subfolder.appending(path: "document"))
  let old = try #require(try disk.search("document").rows.first)
  try FileManager.default.moveItem(at: f.subfolder, to: f.root.appending(path: "São PAULO"))
  #expect(throws: Failure.self) { _ = try disk.resolve(old) }
  let current = try #require(try disk.search("document").rows.first)
  #expect(current.path == "São PAULO/document")
  #expect(try disk.resolve(current).path.hasSuffix("/São PAULO/document"))
}

@Test func editSearchDeepTreeDoesNotDependOnThreadStack() throws {
  let f = try SearchFolder()
  defer { f.remove() }
  let disk = try f.location()
  let fm = FileManager.default
  var deepest = f.root
  for _ in 0..<127 {
    deepest = deepest.appending(path: "z")
    try fm.createDirectory(at: deepest, withIntermediateDirectories: false)
  }
  let file = deepest.appending(path: "Leaf")
  try Data().write(to: file)
  let hit = try #require(try disk.search("leaf").rows.first)
  #expect(try disk.resolve(hit).path == file.path)
  let tooDeep = deepest.appending(path: "next")
  try fm.createDirectory(at: tooDeep, withIntermediateDirectories: false)
  try Data().write(to: tooDeep.appending(path: "Another leaf"))
  #expect(throws: Failure.self) { _ = try disk.search("leaf") }
}

@Test func editSearchPaginatesAcrossFolders() throws {
  let f = try SearchFolder()
  defer { f.remove() }
  let disk = try f.location()
  let limit = EditSearchPage.limit
  for index in 0..<(limit + 1) {
    for folder in [f.root, f.subfolder] {
      try Data().write(to: folder.appending(path: "Name-\(index).txt"))
    }
  }
  let fake = f.root.appending(path: "Reports.txt")
  try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: false)
  try Data().write(to: fake.appending(path: "Ignore.txt.bak"))
  let folders = try disk.search("", filter: .init(.folders))
  #expect(Set(folders.rows.map(\.path)) == Set(["São Paulo", "Reports.txt"]))
  let onlyText = SearchFilter(.files, fileExtension: ".TXT")
  let nested = try disk.search("SAO PAULO/", skip: limit, filter: onlyText)
  #expect(nested.rows.count == 1 && !nested.more && nested.rows.first?.parent == "São Paulo")
  let bySuffix = try disk.search("", skip: 2 * limit, filter: onlyText)
  #expect(bySuffix.rows.count == 2 && !bySuffix.more)
  let partial = try disk.search("Reports.txt/", filter: .init(.files, fileExtension: "txt.bak"))
  #expect(partial.rows.map(\.path) == ["Reports.txt/Ignore.txt.bak"])
  try FileManager.default.removeItem(at: fake)
  let first = try disk.search(".txt", skip: -1)
  let next = try disk.search(".txt", skip: limit)
  let last = try disk.search(".txt", skip: limit * 2)
  #expect(first.rows.count == limit && first.more)
  #expect(next.rows.count == limit && next.more)
  #expect(last.rows.count == 2 && !last.more)
  let all = first.rows + next.rows + last.rows
  #expect(Set(all.map(\.id)).count == 2 * (limit + 1))
  #expect(try disk.search("name", skip: Int.max).rows.isEmpty)
  #expect(try disk.search("name", skip: limit + 2).more == false)
}

#if DEBUG
  @Test func editSearchCancelsDuringTraversalAndRejectsDrift() async throws {
    let f = try SearchFolder()
    defer { f.remove() }
    let disk = try f.location()
    let subfolder = f.subfolder
    let task = Task {
      try EditSearchLocation.$visiting.withValue({ path in
        if !path.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
      }) { try disk.search("", filter: .init(.files, fileExtension: "pdf")) }
    }
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(throws: Failure.self) {
      _ = try EditSearchLocation.$visiting.withValue({ path in
        if !path.isEmpty { try Data().write(to: subfolder.appending(path: "arrival")) }
      }) { try disk.search("arrival") }
    }
    #expect(try disk.search("arrival").rows.count == 1)
  }

  @Test func editSearchEmptyQueryDoesNotTouchAnUnmountedDisk() async throws {
    let f = try await LocalRecoveryFixture(bytes: 4)
    defer { f.remove() }
    let empty = try await f.session.searchDisk("  \n ")
    #expect(empty.rows.isEmpty && !empty.more)
    await #expect(throws: Failure.self) { _ = try await f.session.searchDisk("anything") }
    #expect(await f.storage.statistics().requests == 0)
  }
#endif
