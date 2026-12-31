import Foundation
import Testing

@testable import MountCore

struct MultipartListingTests {
  private typealias Parser = MultipartListing

  private let id = "t/+=="
  private let key = "root/é"
  private let identity = "<Bucket>demo</Bucket><Key>root/é</Key>"
  private let token = "<UploadId>t/+==</UploadId>"
  private let tag = "<ETag>&quot;é&quot;</ETag>"
  private let final = "<IsTruncated>false</IsTruncated>"
  private let more = "<IsTruncated>true</IsTruncated>"

  private func xml(_ root: String, _ body: String) -> Data {
    Data("<\(root) xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(body)</\(root)>".utf8)
  }

  @Test func onlyUseAnUnambiguousUploadIDForTheFirstPartAndCleanup() throws {
    func start(_ fields: String, root: String = "InitiateMultipartUploadResult") throws -> String {
      try Parser.initiated(xml(root, fields), bucket: "demo", key: key)
    }
    let valid = identity + token
    #expect(try start(valid) == id)
    #expect(try start(valid, root: "InitiateMultipartUpload") == id)
    for root in ["Error", "InitiateMultipartUploadResponse", "CompleteMultipartUploadResult"] {
      #expect(throws: Failure.self) { try start(valid, root: root) }
    }
    for invalid in [
      token, identity, valid + token, valid + "<UploadId>other</UploadId>", valid + "<Error/>",
      valid + "<Bucket>demo</Bucket>", valid + "<Key>root/é</Key>",
      identity + "<UploadId/>", identity + "<UploadId>one<id>two</id></UploadId>",
      identity + "<UploadId>  </UploadId>",
      identity + "<UploadId>\(String(repeating: "1", count: 2049))</UploadId>",
      valid.replacingOccurrences(of: "demo", with: "test"),
      "<Bucket>demo</Bucket><Key>root/e\u{0301}</Key>" + token,
    ] {
      #expect(throws: Failure.self) { try start(invalid) }
      #expect(throws: Failure.self) { try start(invalid, root: "InitiateMultipartUpload") }
    }
  }

  @Test func successfulStatusAloneDoesNotConfirmAnObjectOrACopyPart() throws {
    func finish(_ fields: String) throws -> String {
      try Parser.completed(
        xml("CompleteMultipartUploadResult", fields), bucket: "demo", key: key, upload: id)
    }
    func copied(_ fields: String) throws -> String {
      try Parser.copied(xml("CopyPartResult", fields))
    }
    #expect(try finish(identity + tag) == "\"é\"")
    #expect(try copied(tag) == "\"é\"")
    for extra in [
      "", "<ETag/>", "<ETag>weak</ETag>", tag + tag, "<ETag>\"\"</ETag>",
      "<ETag>\"a\"b\"</ETag>", "<ETag>\"a&amp;b\"</ETag>", "<Error/>" + tag,
      "<ETag>\"a<Inner/>b\"</ETag>",
    ] {
      #expect(throws: Failure.self) { try finish(identity + extra) }
      #expect(throws: Failure.self) { try copied(extra) }
    }
    for invalid in [
      tag, identity + tag + identity, identity + tag + "<UploadId>other</UploadId>",
      "<Bucket>demo</Bucket><Key>wrong</Key>" + tag,
    ] {
      #expect(throws: Failure.self) { try finish(invalid) }
    }
  }

  private func list(_ body: String, cursor: UploadCursor? = nil) throws -> IncompletePage {
    var p = Profile()
    p.kind = .s3
    p.bucket = "demo"
    p.root = "root"
    return try Parser.uploads(
      xml("ListMultipartUploadsResult", "<Bucket>demo</Bucket>" + body),
      profile: p, prefix: "root/", requested: key, after: cursor)
  }

  @Test func uploadPagesPreserveExactKeysAndCheckEveryEcho() throws {
    let stamp = "<Initiated>2026-12-31T00:00:00.532Z</Initiated>"
    let prefix = "<Prefix>root/é</Prefix>"
    let fields = "<Key>root/é</Key>" + stamp + token
    let row = "<Upload>\(fields)</Upload>"
    let markers =
      "<NextKeyMarker>root/é</NextKeyMarker><NextUploadIdMarker>t/+==</NextUploadIdMarker>"
    let page = try list(prefix + more + row + markers)
    let cursor = try #require(page.next)
    #expect(page.uploads.map(\.id) == [id])
    #expect(page.uploads.map(\.path) == ["é"])
    let echo = "<KeyMarker>root/é</KeyMarker><UploadIdMarker>t/+==</UploadIdMarker>"
    #expect(try list(echo + final, cursor: cursor).uploads.isEmpty)
    #expect(try list(final + "<NextUploadIdMarker/>").next == nil)
    for body in [
      row, final + final, final + markers, final + row + row,
      final + "<Prefix>root/e\u{0301}</Prefix>", final + row + prefix + prefix,
      final + "<CommonPrefixes/>", final + "<EncodingType>url</EncodingType>",
      final + "<UploadIdMarker>stale</UploadIdMarker>", final + "<Bucket/>", more + markers,
      more + row, more + row + markers + markers, more + row + "<NextKeyMarker>bad</NextKeyMarker>",
    ] {
      #expect(throws: Failure.self) { try list(body) }
    }
    for extra in [stamp, token, "<Key>root/é</Key>", "<Error/>"] {
      #expect(throws: Failure.self) { try list(final + "<Upload>\(fields)\(extra)</Upload>") }
    }
    #expect(throws: Failure.self) { try list(more + row + markers, cursor: cursor) }
    #expect(throws: Failure.self) { try list(final + "<KeyMarker/>", cursor: cursor) }
  }

  @Test func onlyCompleteAndUnambiguousPartListsCanBeReviewed() throws {
    let one = "<PartNumber>1</PartNumber>"
    let size = "<Size>48</Size>"
    let fields = one + size + tag
    let first = "<Part>\(fields)</Part>"
    let next = "<NextPartNumberMarker>1</NextPartNumberMarker>"
    func accept(_ page: inout Parser.Parts, _ body: String) throws {
      try page.accept(
        xml("ListPartsResult", identity + token + body), bucket: "demo", key: key, upload: id)
    }
    var page = Parser.Parts()
    try accept(&page, more + first + next)
    #expect(page.marker == 1 && !page.finished)
    for body in [final + first, final + "<PartNumberMarker>0</PartNumberMarker>", more + next] {
      #expect(throws: Failure.self) { try accept(&page, body) }
      #expect(page.marker == 1 && !page.finished && page.records.count == 1)
    }
    let second = "<Part><PartNumber>3</PartNumber>\(size)\(tag)</Part>"
    try accept(&page, "<PartNumberMarker>1</PartNumberMarker>" + second + final)
    #expect(page.finished && page.records.map(\.id) == [1, 3])
    #expect(throws: Failure.self) { try accept(&page, final) }

    for marker in [next, "<NextPartNumberMarker>0</NextPartNumberMarker>", ""] {
      var ok = Parser.Parts()
      try accept(&ok, first + final + marker)
      #expect(ok.finished && ok.records.count == 1)
    }
    var empty = Parser.Parts()
    try accept(&empty, final)
    #expect(empty.finished && empty.records.isEmpty)
    var fresh = Parser.Parts()
    for body in [
      final + first + first, more + first, final + token, final + identity, final + final,
      more + next, final + second + next, more + first + next + next,
      more + first + "<NextPartNumberMarker>2</NextPartNumberMarker>",
      "<IsTruncated>0</IsTruncated>",
    ] {
      #expect(throws: Failure.self) { try accept(&fresh, body) }
    }
    for row in [
      fields + one, fields + size, fields + tag, one + tag, size + tag, one + size,
      one + tag + "<Size>+1</Size>", one + tag + "<Size>5368709121</Size>",
      "<PartNumber>10001</PartNumber>" + tag + size,
      "<PartNumber>+1</PartNumber>" + tag + size, fields + "<Error/>",
    ] {
      #expect(throws: Failure.self) { try accept(&fresh, final + "<Part>\(row)</Part>") }
    }
    #expect(fresh.records.isEmpty && !fresh.finished)
  }

  @Test func useProtocolBytesEvenForCanonicallyEquivalentStrings() {
    let first = UploadReview.Part(id: 1, bytes: 6, tag: "\"é\"")
    let peer = UploadReview.Part(id: 1, bytes: 6, tag: "\"e\u{0301}\"")
    #expect(first != peer)
    #expect(UploadCursor(key: "é", upload: id) != UploadCursor(key: "e\u{0301}", upload: id))
    #expect(UploadCursor(key: key, upload: "é") != UploadCursor(key: key, upload: "e\u{0301}"))
  }
}
