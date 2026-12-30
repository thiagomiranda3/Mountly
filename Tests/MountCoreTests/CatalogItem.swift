import Foundation
import Testing

@testable import MountCore

@Test func strictSingleCatalogRows() throws {
  let leaf = Entry(name: "file-01.txt", size: 12, etag: "\"A\"")
  #expect(CatalogItem.ftpList(leaf.name) == "LIST file-01.txt")
  for bad in [
    "", "..", "/-r", "../x", "-l", "/a", "a/*", "a b", "*", "?", "[ab]", "a\r\nb", "a\\b", "z\u{0}",
    "x+", "-",
  ] {
    #expect(CatalogItem.ftpList(bad) == nil)
  }
  try CatalogItem.confirm([leaf], expected: leaf)
  for rows in [
    [], [leaf, leaf], [Entry(name: "no.txt", size: 12, etag: "\"A\"")],
    [Entry(name: leaf.name, directory: true, size: 12, etag: "\"A\"")],
    [Entry(name: leaf.name, size: 12, etag: "\"B\"")],
    [Entry(name: leaf.name, size: 13, etag: "\"A\"")],
  ] {
    #expect(throws: Failure.self) { try CatalogItem.confirm(rows, expected: leaf) }
  }
  let unicode = Entry(name: "café")
  #expect(throws: Failure.self) {
    try CatalogItem.confirm(
      [Entry(name: unicode.name.decomposedStringWithCanonicalMapping)], expected: unicode)
  }
}

@Test func catalogDAVPointQuery() throws {
  let base = try #require(URL(string: "https://catalog.invalid/dir/"))
  func parse(_ names: [String]) throws -> [Entry] {
    let parser = DAVListing(base: base, folder: "dir", remaining: 1, query: .item("a b"))
    let rows = names.map { href in
      "<response><href>" + href
        + "</href><propstat><prop><getcontentlength>4</getcontentlength><getetag>\"tag\"</getetag></prop><status>HTTP/1.1 200 OK</status></propstat></response>"
    }.joined()
    return try parser.parse(Data(("<multistatus xmlns=\"DAV:\">" + rows + "</multistatus>").utf8))
  }
  let wanted = "/dir/a%20b"
  #expect(try parse([wanted]).first?.size == 4)
  for bad in [
    ["/dir/b/../a%20b"], ["/dir/./a%20b"], ["/dir/"], ["/dir/", wanted], [wanted, wanted],
    ["/dir/other"], ["/dir/sub/a%20b"],
    [wanted + "/"], ["https://other.invalid" + wanted], [wanted + "?alt=1"], ["/dir/a%2fb"],
  ] {
    #expect(throws: Failure.self) { try parse(bad) }
  }
}

@Test func catalogSSHTimeAndSize() throws {
  let stamp: Int64 = 1_780_000_020
  let now = stamp - stamp % 60
  let item = Entry(name: "clock", size: 12, modified: Date(timeIntervalSince1970: Double(now)))
  try CatalogItem.confirmSSH(item, size: 12, modified: now + 59)
  #expect(throws: Failure.self) { try CatalogItem.confirmSSH(item, size: 13, modified: now) }
  for value in [now - 1, now + 60, -1, Int64.max] {
    #expect(throws: CatalogItem.self) {
      try CatalogItem.confirmSSH(item, size: 12, modified: value)
    }
  }
  for date in [Date.distantPast, Date.distantFuture, Date(timeIntervalSince1970: .infinity)] {
    let old = Entry(name: "unknown", size: 12, modified: date)
    #expect(throws: CatalogItem.self) { try CatalogItem.confirmSSH(old, size: 12, modified: now) }
  }
}
