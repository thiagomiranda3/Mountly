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
  let listing = Data(("total 2\r\n" + row + ".\r\n" + row + "a\n\n" + row + " b").utf8)
  #expect(try Listing.unix(listing, remaining: 2).map(\.name) == ["a", " b"])
  #expect(throws: Failure.self) { try Listing.unix(listing, remaining: 1) }
}
