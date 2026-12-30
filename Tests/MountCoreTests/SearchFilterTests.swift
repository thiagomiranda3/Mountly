import Foundation
import Testing

@testable import MountCore

@Test func searchFilterHandlesExtensionsAsSuffixesOfFilesOnly() throws {
  func names(_ suffix: String, _ query: String = "") throws -> [String] {
    let batch = [
      Entry(name: "Pasta.pdf", directory: true), Entry(name: ".pdf"), Entry(name: ".hidden.PDF"),
      Entry(name: "Olá.PdF"), Entry(name: "draft.pdf.bak"), Entry(name: "pdf"),
      Entry(name: "Filepdf"), Entry(name: "backup.tar.gz"), Entry(name: "backup.GZ"),
      Entry(name: "x.RÉSUMÉ"), Entry(name: "x.re\u{301}sume\u{301}"), Entry(name: "x.resume"),
      Entry(name: "final."),
    ]
    let filter = SearchFilter(.files, fileExtension: suffix)
    return try Storage.filtered(batch, query: query, skip: 0, filter: filter).entries.map(\.name)
  }
  #expect(try names(" .Pdf ") == [".hidden.PDF", "Olá.PdF"])
  #expect(try names("pdf", "OLA") == ["Olá.PdF"])
  #expect(try names("pdf", "pasta").isEmpty)
  #expect(try names("*.pdf").isEmpty)
  #expect(try names(".").isEmpty)
  #expect(try names("tar.gz") == ["backup.tar.gz"])
  #expect(try names(".gz") == ["backup.tar.gz", "backup.GZ"])
  #expect(try names(".résumé").count == 2)
  #expect(try names("RESUME") == ["x.resume"])
  #expect(try names("  ").count == 12)
}

@Test func searchFilterRunsBeforePaginationAndPreservesOrder() throws {
  var batch = [Entry]()
  for i in 0..<126 {
    batch.append(Entry(name: "Folder-\(i).PDF", directory: true))
    batch.append(Entry(name: "Note-\(i).pdf.partial"))
    batch.append(Entry(name: "Note-\(i).PDF"))
  }
  let filter = SearchFilter(.files, fileExtension: "pdf")
  let first = try Storage.filtered(batch, query: "", skip: -1, filter: filter)
  let second = try Storage.filtered(batch, query: "note-", skip: 60, filter: filter)
  let last = try Storage.filtered(batch, query: "", skip: 120, filter: filter)
  #expect(first.entries.count == 60 && first.more && first.total == batch.count)
  #expect(second.entries.count == 60 && second.more)
  #expect(last.entries.count == 6 && !last.more)
  let names = (first.entries + second.entries + last.entries).map(\.name)
  #expect(names == (0..<126).map { "Note-\($0).PDF" })
  let folders = try Storage.filtered(batch, query: "", skip: 120, filter: .init(.folders))
  #expect(folders.entries.count == 6 && folders.entries.allSatisfy(\.directory))
  let beyond = try Storage.filtered(batch, query: "", skip: Int.max, filter: filter)
  #expect(beyond.entries.isEmpty && !beyond.more)
}

@Test func searchFilterHonorsCancellationBeforeReturningAnyPage() async throws {
  let rows = (0..<5000).map { Entry(name: "\($0).txt") }
  let pending = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try Storage.filtered(rows, query: "", skip: 0, filter: .init(.files))
  }
  await #expect(throws: CancellationError.self) { _ = try await pending.value }
}
