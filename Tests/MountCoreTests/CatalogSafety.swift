import Foundation
import Testing

@testable import MountCore

@Test func completeWebDAVCatalog() throws {
  let base = "https://example.invalid/dados%20a/"
  let status = "<status>HTTP/1.1 200 OK</status>"
  let length = "<getcontentlength>42</getcontentlength>"
  let tag = "<getetag>&quot;v1&quot;</getetag>"
  let collection = "<resourcetype><collection/></resourcetype>"
  func part(_ props: String) -> String {
    "<propstat><prop>" + props + "</prop>" + status + "</propstat>"
  }
  func response(_ path: String, _ props: String) -> String {
    "<response><href>" + path + "</href>" + props + "</response>"
  }
  func list(_ rows: String, remaining: Int? = nil) throws -> [Entry] {
    let body = "<multistatus xmlns=\"DAV:\">" + rows + "</multistatus>"
    return try Listing.dav(Data(body.utf8), base: base, in: "dados a", remaining: remaining)
  }
  let original = response(base, part(collection))
  let file = response("/dados%20a/a%20%2B%23.txt", part(length) + part(tag))
  let folder = response("Caf%C3%A9/", part(collection))
  let root = try list(original, remaining: 0)
  #expect(root.isEmpty)
  let entries = try list(original + file + folder, remaining: 2)
  #expect(entries.map(\.name) == ["a +#.txt", "Café"])
  #expect(entries.first?.size == 42 && entries.first?.etag == "\"v1\"")
  #expect(entries.last?.directory == true)
  let extra =
    "<propstat><prop><unsupported/></prop><status>HTTP/1.1 404 Not Found</status></propstat>"
  let alternate = try list(
    response("notes", extra + part("<getcontentlength><![CDATA[1]]></getcontentlength>")))
  #expect(alternate.count == 1 && alternate.first?.size == 1)
  #expect(throws: Failure.self) { try list(original + file + folder, remaining: 1) }
  for bad in [
    file, response("b", part(length + length)), response("hidden", extra),
    response("a%2Fb", part(length)), response("a%2fb", part(length)),
    response("other/name", part(length)),
    response("https://elsewhere.invalid/dados%20a/another", part(length)),
    response("file?version=A", part(length)), response("#fragment", part(length)),
    response("b", part("<getcontentlength>-2</getcontentlength>")),
    response("b", part(length) + part(length)),
    response("x</href><href>y", part(length)), "<response>", "<response xmlns=\"other\"/>",
    "<response><href>nobody</href><status>HTTP/1.1 404 Missing</status></response>",
    response("b", part(length)).replacingOccurrences(of: "200 OK", with: "503 Busy"),
  ] {
    #expect(throws: (any Error).self) { try list(original + file + bad) }
  }
  let truncated = "<multistatus>" + file + "<response>"
  #expect(throws: Failure.self) { try Listing.dav(Data(truncated.utf8), base: base) }
}

@Test func unixListingBudget() throws {
  let row = "-rw-r--r-- 1 user group 42 Dec 16 2025 "
  let listing = Data(("total 2\r\n" + row + ".\r\n" + row + "a\n\n" + row + " b\n").utf8)
  #expect(try Listing.unix(listing, remaining: 2).map(\.name) == ["a", " b"])
  #expect(throws: Failure.self) { try Listing.unix(listing, remaining: 1) }
}

@Test func incompleteUnixNamesNeverBecomeFiles() throws {
  let prefix = "-rw-r--r-- 1 fixture group 65536 Dec 16 2025 "
  let good = prefix + "photo-00001.png\r\n"
  let last = prefix + "  photo-00002.png"
  for n in 1...last.utf8.count {
    let bytes = Data(good.utf8) + Data(last.utf8.prefix(n))
    #expect(throws: Failure.self) { try Listing.unix(bytes) }
  }
  for separator in ["\r", "\u{85}", "\u{b}", "\u{c}", "\u{2028}", "\u{2029}"] {
    let data = Data((good + last + separator + good).utf8)
    #expect(throws: Failure.self) { try Listing.unix(data) }
  }
  for ending in ["\n", "\r\n"] {
    let data = Data((good + last + ending).utf8)
    #expect(try Listing.unix(data).map(\.name) == ["photo-00001.png", "  photo-00002.png"])
  }
  #expect(try Listing.unix(Data()).isEmpty)
}

@Test func s3ListingMatchesItsRequest() throws {
  let prefix = "Café/"
  func list(_ header: String, _ body: String = "", limit: Int = 1000) throws -> [Entry] {
    let xml =
      "<ListBucketResult><IsTruncated>false</IsTruncated>" + header + body + "</ListBucketResult>"
    return try Listing.s3(Data(xml.utf8), prefix: prefix, token: "opaque%2F", limit: limit).0
  }
  let header =
    "<EncodingType>url</EncodingType><Prefix>Caf%C3%A9%2F</Prefix>"
    + "<Delimiter>%2F</Delimiter><ContinuationToken>opaque%2F</ContinuationToken>"
  let rows =
    "<Contents><Key>Caf%C3%A9%2F100%25%20%252F+.txt</Key><Size>0</Size></Contents>"
    + "<CommonPrefixes><Prefix>Caf%C3%A9%2Fsub%2F</Prefix></CommonPrefixes>"
  let entries = try list(header, rows)
  #expect(entries.map(\.name) == ["100% %2F+.txt", "sub"])
  #expect(entries.last?.directory == true)
  let raw = "<Contents><Key>Café/100%20.txt</Key><Size>0</Size></Contents>"
  #expect(try list("", raw).first?.name == "100%20.txt")
  #expect(throws: Failure.self) { try list(header, rows, limit: 1) }
  #expect(throws: Failure.self) { try list(header + "<MaxKeys>1</MaxKeys>", rows) }
  #expect(throws: Failure.self) {
    try list(header, rows.replacingOccurrences(of: "%25", with: "%gg"))
  }
  for field in [
    "<EncodingType>other</EncodingType>", "<StartAfter>other</StartAfter>",
    "<Delimiter>|</Delimiter>", "<Prefix>Cafe\u{301}/</Prefix>", "<Prefix>wrong/</Prefix>",
    "<ContinuationToken>opaque/</ContinuationToken>",
    "<Prefix>Café/</Prefix><Prefix>Café/</Prefix>", "<KeyCount>0</KeyCount><KeyCount>0</KeyCount>",
  ] {
    #expect(throws: Failure.self) { try list(field) }
  }
}
