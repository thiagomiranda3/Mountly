import Foundation
import Testing

@testable import MountCore

private func responses(_ content: String) throws -> [XMLNode] {
  let data = Data("<D:multistatus xmlns:D=\"DAV:\">\(content)</D:multistatus>".utf8)
  let root = try #require(try Listing.document(data).rootElement())
  return Listing.children(root, "response")
}

private func fields(_ response: XMLNode) throws -> XMLNode {
  let status = try #require(Listing.children(response, "propstat").first)
  #expect(Listing.value(status, "status") == "HTTP/1.1 200 OK")
  return try #require(Listing.children(status, "prop").first)
}

@Test func davPropertiesKeepExactNameAndTagThroughXMLParsing() throws {
  let entered = "Pasta + #1/Cafe\u{301}"
  let row = Entry(
    name: "\u{301} &\u{301} <\u{301} >\u{301} ]]>\u{301} #1% 🥭", size: 3_145_733,
    etag: "\"&\u{301}<\u{301}>\u{301}\"")
  var props = DAVProperties(route: "/demo", path: entered, date: httpDateFormatter(), native: true)
  var xml = ""
  props.appendRequested(Entry(name: "Café", directory: true), to: &xml)
  props.appendChild(row, to: &xml)
  props.appendChild(Entry(name: "&amp;", directory: true), to: &xml)
  let results = try responses(xml)
  try #require(results.count == 3)
  let folder = "/demo/Pasta%20%2B%20%231/Cafe%CC%81/"
  #expect(Listing.value(results[0], "href") == folder)
  #expect(Listing.value(results[2], "href") == folder + "%26amp%3B/")
  let displayed = try fields(results[0])
  #expect(Listing.value(displayed, "displayname").utf8.elementsEqual("Café".utf8))
  #expect(Listing.children(displayed, "getcontentlength").isEmpty)
  let href = try #require(Listing.value(results[1], "href").removingPercentEncoding)
  #expect(href.utf8.elementsEqual(("/demo/" + entered + "/" + row.name).utf8))
  let actual = try fields(results[1])
  #expect(Listing.value(actual, "displayname").utf8.elementsEqual(row.name.utf8))
  #expect(Listing.value(actual, "getetag").utf8.elementsEqual(row.etag.utf8))
  #expect(Listing.value(actual, "getcontentlength") == "3145733")
  #expect(Listing.children(actual, "creationdate").isEmpty)
  let literal = try fields(results[2])
  #expect(Listing.value(literal, "displayname") == "&amp;")
}

@Test func davPropertiesReuseDatesOnlyWithinTheCurrentResponse() throws {
  let first = Date(timeIntervalSince1970: 1_798_633_020)
  let dates = [first, first, first + 60, Date(timeIntervalSince1970: 0), first]
  for native in [false, true] {
    let formatter = httpDateFormatter()
    var props = DAVProperties(route: "/v", path: "", date: formatter, native: native)
    var xml = ""
    props.appendRequested(.root, to: &xml)
    for (index, date) in dates.enumerated() {
      props.appendChild(Entry(name: "\(index)", modified: date), to: &xml)
    }
    let items = try responses(xml)
    try #require(items.count == 1 + dates.count)
    #expect(Listing.value(items[0], "href") == "/v/")
    for (index, date) in dates.enumerated() {
      let result = items[index + 1]
      let actual = try fields(result)
      #expect(Listing.value(result, "href") == "/v/\(index)")
      #expect(Listing.value(actual, "getlastmodified") == formatter.string(from: date))
      let birth = native && date.timeIntervalSince1970 > 0 ? date.ISO8601Format() : ""
      #expect(Listing.value(actual, "creationdate") == birth)
    }
  }
}

@Test func davPropertiesOmitOnlyFieldsThatCannotRoundTripAndKeepTheirURLs() throws {
  let bad = String(decoding: [0xEF, 0xBF, 0xBF], as: UTF8.self)
  let other = String(decoding: [0xEF, 0xBF, 0xBE], as: UTF8.self)
  let allowed = "A\tB\nC\rD = \u{fe0f} & í"
  var props = DAVProperties(route: "/v", path: "a", date: httpDateFormatter(), native: false)
  var xml = ""
  props.appendRequested(Entry(name: "a", etag: "bad\0tag"), to: &xml)
  props.appendChild(Entry(name: bad, etag: other), to: &xml)
  props.appendChild(Entry(name: "next", etag: allowed), to: &xml)
  let items = try responses(xml)
  try #require(items.count == 3)
  #expect(Listing.value(items[0], "href") == "/v/a")
  #expect(Listing.value(items[1], "href") == "/v/a/%EF%BF%BF")
  #expect(try Listing.children(fields(items[0]), "getetag").isEmpty)
  #expect(try Listing.children(fields(items[1]), "getetag").isEmpty)
  #expect(try Listing.children(fields(items[1]), "displayname").isEmpty)
  let actual = try fields(items[2])
  #expect(Listing.value(actual, "getetag").utf8.elementsEqual(allowed.utf8))
  #expect(Listing.value(actual, "displayname") == "next")
}

@Test func davPropertiesKeepDeepPathsAndRootFileSpelling() throws {
  let component = String(repeating: "a", count: 30) + "+"
  let path = Array(repeating: component, count: 128).joined(separator: "/")
  try #require(path.utf8.count == 4095)
  var props = DAVProperties(route: "/r", path: path, date: httpDateFormatter(), native: true)
  var xml = ""
  props.appendRequested(Entry(name: component, size: 7), to: &xml)
  let entry = try #require(try responses(xml).first)
  let link = try #require(Listing.value(entry, "href").removingPercentEncoding)
  #expect(link.utf8.elementsEqual(("/r/" + path).utf8))
}
