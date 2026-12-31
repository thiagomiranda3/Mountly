import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func finderCandidateRejectsIncompleteReadsAndChangedListings() throws {
  let file = Entry(name: "test", size: 4, etag: "abc.def:12-_")
  let data = Data("text".utf8)
  let candidate = try #require(file.davRetentionProbe)
  #expect(candidate.versioned && candidate.etag == "\"abc.def:12-_\"")
  #expect(file.versioned == false)
  #expect(candidate.davRetentionProbe == candidate)
  for bad in [
    "", "W/\"abc\"", "w/\"abc\"", "*", "x,y", "a b", "a\r\nb", "\"a", "a\"",
    String(repeating: "a", count: 255),
  ] {
    #expect(!Entry(name: "test", etag: bad).canCheckDAVRetention)
  }
  #expect(!Entry(name: "test", directory: true, etag: "token").canCheckDAVRetention)
  #expect(!Entry(name: "test", size: -1, etag: "token").canCheckDAVRetention)
  for mode in [
    "complete", "missing", "other", "interrupted", "partial", "session", "quoted", "if-match",
  ] {
    let store = FinderVersions(webDAV: mode != "other")
    store.observe("test", file, session: 1)
    if mode != "missing" {
      let end = mode == "partial" ? 2 : 4
      let read = store.beginRead("test", file, range: 0..<Int64(end), session: 1)
      if mode == "other" {
        #expect(read == nil)
      } else {
        var reader = try #require(read)
        reader.received(data.prefix(end))
        store.endRead(reader, success: mode != "interrupted")
      }
    }
    if mode == "quoted" { store.observe("test", candidate, session: 1) }
    func consume() throws -> FinderVersions.Selection {
      try store.take(
        "test", ifMatch: mode == "if-match" ? candidate.etag : nil,
        session: mode == "session" ? 2 : 1)
    }
    if mode == "missing" {
      let unopened = try consume()
      #expect(unopened.delivery == nil)
      #expect(unopened.matches(file, on: .dav))
      #expect(!unopened.matches(file, on: .s3))
      var stale = file
      stale.size += 1
      #expect(!unopened.matches(stale, on: .dav))
      stale = file
      stale.modified = Date(timeIntervalSince1970: 60)
      #expect(!unopened.matches(stale, on: .dav))
      #expect(!unopened.matches(candidate, on: .dav))
    } else if mode == "complete" {
      let selection = try consume()
      #expect(selection.tag == file.etag)
      #expect(selection.delivery?.digest == Data(SHA256.hash(data: data)))
      #expect(throws: Failure.self) { try consume() }
    } else {
      #expect(throws: Failure.self, "\(mode)") { try consume() }
    }
  }
}

func checkFinderDAVToken(_ storage: Storage) async throws {
  let client = try await NetworkVolume(storage)
  defer { client.stop() }
  let original = Data("protected content".utf8)
  let invalid = [
    "missing", "weak", "different", "changed", "repeated", "unread", "empty-missing", "lost",
    "trailer", "empty-trailer", "extra-trailer", "partial",
    "head-weak", "head-missing", "head-short", "head-repeated", "head-stale", "head-then-changed",
  ]
  for mode in invalid + ["ok", "empty", "head-ok", "head-empty"] {
    let path = "raw-\(mode).txt"
    let expected = mode.hasPrefix("empty") || mode == "head-empty" ? Data() : original
    storage.refresh()
    let source = try await storage.stat(path)
    try #require(!source.versioned && source.canCheckDAVRetention)
    if mode == "partial" {
      let partial = try await client.call("GET", path, ["Range": "bytes=0-3"])
      try #require(partial.status == 206 && partial.data == original.prefix(4))
    } else if mode == "unread" || mode.hasPrefix("head-") {
      let result = try await client.call("PROPFIND", path, ["Depth": "0"])
      try #require(result.status == 207)
    } else {
      let result = try await client.call("GET", path, [:])
      try #require(result.status == 200 && result.data == expected)
    }
    let deletion = try await client.call("DELETE", path, [:])
    if invalid.contains(mode) {
      try #require(deletion.status >= 400, "Unsafe MOVE for \(mode)")
      storage.refresh()
      try #require(try await storage.stat(path) == source)
      continue
    }
    try #require(deletion.status == 204, "Unexpected status \(deletion.status) for \(mode)")
    storage.refresh()
    let entries = try await storage.list("")
    try #require(!entries.contains { $0.name == path })
    let retained = try #require(entries.first { S3Trash.original($0.name) == path })
    try #require(retained.canCheckDAVRetention && !retained.versioned)
    try await storage.apply(.trashDAV(path, retained, restoring: true), to: retained.name)
    storage.refresh()
    try #require(try await storage.stat(path) == source)
    try #require(try await storage.stat(retained.name) == retained)
  }
  print(
    "PASS DAV strong response with an unquoted listing, opened and unopened files, restore and eighteen refusals"
  )
}
