import Foundation
import Testing

@testable import MountCore

@Test func nativeS3ReplayRequiresAnExactVersionedResponse() throws {
  let entry = Entry(
    name: "Relatório", size: 2 << 20, modified: Date(timeIntervalSince1970: 300), etag: "\"tag\"")
  let path = "Prévia/" + entry.name
  let headers = [
    "content-length": String(entry.size),
    "etag": entry.etag,
    "last-modified": httpDateFormatter().string(from: entry.modified),
    "x-amz-version-id": "revision.1+/=",
  ]
  let identity = try #require(S3ReadRevision(path: path, entry: entry, fields: headers))
  for name in headers.keys {
    var missing = headers
    missing[name] = nil
    #expect(S3ReadRevision(path: path, entry: entry, fields: missing) == nil)
  }
  for (name, value) in [
    ("content-length", String(entry.size - 1)), ("last-modified", "unavailable"),
    ("etag", "\"TAG\""), ("x-amz-delete-marker", "true"), ("x-amz-restore", "ongoing-request"),
    ("x-amz-version-id", "null"), ("x-amz-version-id", "NULL"),
    ("x-amz-version-id", ""), ("x-amz-version-id", " \n"),
    ("x-amz-version-id", String(repeating: "x", count: 1025)),
  ] {
    var changed = headers
    changed[name] = value
    #expect(S3ReadRevision(path: path, entry: entry, fields: changed) == nil)
  }
  var later = headers
  later["x-amz-version-id"] = "Revision.1+/="
  let other = try #require(S3ReadRevision(path: path, entry: entry, fields: later))
  #expect(other != identity)
  let spelling = "Pre\u{301}via/" + entry.name
  let differentKey = try #require(S3ReadRevision(path: spelling, entry: entry, fields: headers))
  #expect(differentKey != identity)
  #expect(
    S3ReadRevision(path: path.decomposedStringWithCanonicalMapping, entry: entry, fields: headers)
      == nil)
  for length: Int64 in [(2 << 20) - 1, (16 << 20) + 1] {
    var item = entry
    item.size = length
    var response = headers
    response["content-length"] = String(length)
    #expect(S3ReadRevision(path: path, entry: item, fields: response) == nil)
  }
  var weak = entry
  weak.etag = "W/" + entry.etag
  var response = headers
  response["etag"] = weak.etag
  #expect(S3ReadRevision(path: path, entry: weak, fields: response) == nil)
}
