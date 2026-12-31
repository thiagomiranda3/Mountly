import Foundation
import Testing

@testable import MountCore

struct BatchUploadsTests {
  @Test func onlyTheFirstUnconfirmedItemCouldHaveStarted() {
    typealias Row = S3BatchRecord.Item
    let digest = Data(repeating: 7, count: 32)
    let parts: [Row] = [
      .init(key: "large", bytes: (16 << 20) + 1, digest: digest),
      .init(key: "folder", bytes: 0, digest: nil),
      .init(key: "small", bytes: (16 << 20) - 1, digest: digest),
      .init(key: "exact", bytes: 16 << 20, digest: digest),
    ]
    for (count, expected) in [0: "large", 3: "exact"] {
      #expect(S3BatchRecord.multipartCandidate(parts, confirmed: count) == expected)
    }
    for count in [-1, 1, 2, 4, Int.max] {
      #expect(S3BatchRecord.multipartCandidate(parts, confirmed: count) == nil)
    }
  }

  private let key = "é/Part"
  private func item(_ path: String, id: String = "trial") -> IncompleteUpload {
    IncompleteUpload(
      path: path, id: id, started: Date(timeIntervalSince1970: 1_800_000_000), target: "test")
  }
  private var token: UploadCursor { .init(key: "base/" + key, upload: "continuation") }

  @Test func excludePrefixSiblingsEvenAcrossPageBoundaries() throws {
    var list = S3BatchUploads.Lookup(key: key)
    try list.accept(.init(uploads: [item(key + "-other")], next: token))
    #expect(list.cursor == token && list.matches.isEmpty)
    try list.accept(
      .init(uploads: [item(key), item(key, id: "other"), item(key + "/child")], next: nil))
    #expect(list.matches.map(\.suffix) == ["trial", "other"])
    #expect(throws: Failure.self) { try list.accept(.init(uploads: [], next: nil)) }
  }

  @Test func refuseAmbiguousPagesBeforeShowingAnEmptyResult() throws {
    let first = IncompletePage(uploads: [item(key)], next: token)
    for page in [
      first, .init(uploads: [item(key)], next: nil),
      .init(uploads: [item(key, id: "second")], next: token),
      .init(uploads: [], next: token),
      .init(uploads: [item(key.decomposedStringWithCanonicalMapping)], next: nil),
      .init(uploads: [item(key.lowercased())], next: nil),
      .init(uploads: [item(key, id: "")], next: nil),
      .init(uploads: [item(key, id: String(repeating: "a", count: 2049))], next: nil),
    ] {
      var lookup = S3BatchUploads.Lookup(key: key)
      try lookup.accept(first)
      #expect(throws: Failure.self) { try lookup.accept(page) }
    }
  }
}
