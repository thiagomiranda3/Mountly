import Foundation
import Testing

@testable import MountCore

private let composed = "caf\u{e9}"
private let decomposed = "cafe\u{301}"

@Test func entryIdentityPreservesRemoteBytes() throws {
  #expect(composed == decomposed)
  let first = Entry(name: composed, size: 12, etag: "\"\(composed)\"")
  let other = Entry(name: decomposed, size: 12, etag: first.etag)
  var changed = first
  changed.etag = "\"\(decomposed)\""
  #expect(first.versioned && changed.versioned && first.etag == changed.etag)
  #expect(first != other)
  #expect(first != changed)
  #expect([first] != [changed])
  #expect(Optional(first) != Optional(other))
  let roundTrip = try JSONDecoder().decode(Entry.self, from: JSONEncoder().encode(first))
  #expect(roundTrip == first)
  for item in [other, changed] {
    #expect(throws: Failure.self) { try CatalogItem.confirm([item], expected: first) }
  }
}

@Test func reviewedS3ObjectPreservesVersionBytes() throws {
  var p = Profile()
  p.name = "Offline"
  p.kind = .demo
  let session = try Storage(Account(p)).currentSession
  p.kind = .s3
  func stored(_ version: String) throws -> S3ObjectInfo {
    try S3ObjectInfo(
      profile: p, path: "file", entry: Entry(name: "file", size: 10, etag: "\"tag\""),
      fields: ["x-amz-version-id": version], session: session)
  }
  let first = try stored(composed)
  #expect(try first == stored(composed))
  #expect(try first != stored(decomposed))
}
