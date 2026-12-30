import Foundation
import Testing

@testable import MountCore

private let folder = "<resourcetype><collection/></resourcetype>"
private let webRoot = "https://example.invalid/Caf%C3%A9/"

private func row(_ href: String, _ properties: String, _ status: String = "HTTP/1.1 200 OK")
  -> String
{
  "<response><href>\(href)</href><propstat><prop>\(properties)</prop><status>\(status)</status></propstat></response>"
}

private func body(_ rows: String) -> Data {
  Data(("<multistatus xmlns=\"DAV:\">" + rows + "</multistatus>").utf8)
}

@Test func davListingRejectsFalseEmptyFolders() throws {
  let selfRow = row("/Caf%C3%A9/", folder)
  #expect(try Listing.dav(body(selfRow), base: webRoot).isEmpty)
  // A server replied with a file, a look-alike path, conflicting
  // properties or a duplicated parent instead of an empty directory.
  let file = "<resourcetype/><getcontentlength>25</getcontentlength>"
  for (example, rows) in [
    ("file", row("/Caf%C3%A9/", file)),
    ("different bytes", row("/Cafe%CC%81/", folder)),
    ("duplicate", selfRow + selfRow),
    ("duplicate property", row("/Caf%C3%A9/", folder + "<resourcetype/>")),
    ("status", row("/Caf%C3%A9/", folder, "bogus 200 OK")),
  ] {
    #expect(throws: (any Error).self, "\(example)") { try Listing.dav(body(rows), base: webRoot) }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DAV_PROBE_PORT"] != nil))
func davEditorProbeRoundTrip() async throws {
  let env = ProcessInfo.processInfo.environment
  let port = try #require(env["MOUNTLY_DAV_PROBE_PORT"].flatMap(Int.init))
  let count = try #require(env["MOUNTLY_DAV_PROBE_COUNT"].flatMap(Int.init))
  func target(_ scenario: String) -> Account {
    var p = Profile()
    p.name = "Test"
    p.kind = .dav
    p.host = "127.0.0.1"
    p.port = port
    p.allowPlain = true
    p.readOnly = false
    p.root = scenario + "/Café & Cia/100% + teste"
    return Account(p)
  }
  try await EditorProbeLab.compare(
    "DAV", check: target("small"), baseline: target("full"), count: count)
  for name in [
    "file", "unknown", "other", "extra", "duplicate", "ambiguous", "failed", "partial", "range",
    "redirect", "huge", "cut", "broken", "denied", "missing", "outside",
  ] {
    do {
      _ = try await target(name).testConnection()
      Issue.record("Accepted a partial or ambiguous collection for \(name)")
    } catch {}
  }
  let isolated = try Storage(target("isolate"))
  #expect(try await isolated.checkConnection() == .available)
  #expect(try await isolated.list("").map(\.name) == ["fresh.txt"])

  var indexed = target("catalog")
  indexed.profile.localDisk = true
  indexed.profile.readOnly = true
  indexed.profile.largeCatalog = true
  indexed.profile.ttl = 3600
  let volume = try Storage(indexed)
  let accepted = try await LargeCatalog.build(volume)
  try await volume.useCatalog(accepted)
  #expect(try await volume.stat("fresh.txt").size == 24)
  do {
    let next = try await LargeCatalog.build(volume)
    try await volume.useCatalog(next)
    Issue.record("Accepted a file as the parent at the end of a multi-page index")
  } catch is Failure {}
  #expect(try await volume.stat("fresh.txt").size == 24)
  await #expect(throws: Failure.self) { _ = try await volume.stat("new-00000.txt") }
  await #expect(throws: Failure.self) { _ = try await volume.stat("new-04095.txt") }
  #expect(try accepted.resolve("fresh.txt").entry.size == 24)
  print(
    "PASS WebDAV late invalid parent discarded all 4096 provisional entries, previous catalog intact"
  )

  let marker = try #require(env["MOUNTLY_DAV_PROBE_SIGNAL"])
  try await EditorProbeLab.cancel(target("cancel"), after: marker)
  print("PASS WebDAV folder probe")
}

@Test func davCollectionAcceptsOnlyTheRequestedPathAsOneDirectory() throws {
  let base = try #require(URL(string: webRoot))
  func check(_ rows: String) throws -> [Entry] {
    try DAVListing(base: base, folder: "", remaining: 0, query: .collection).parse(body(rows))
  }
  let path = "/Caf%C3%A9/"
  let ok = row(path, folder)
  for href in [path, webRoot, "/Caf%C3%A9", "/Caf%c3%a9/"] {
    #expect(try check(row(href, folder)).isEmpty)
  }
  for version in ["HTTP/1.0", "HTTP/1.1", "HTTP/2", "HTTP/2.0", "HTTP/3"] {
    #expect(try check(row(path, folder, version + " 200 OK")).isEmpty)
  }
  // Even a full page with a valid first response cannot be evidence of
  // this particular collection if it contains additional or foreign rows.
  for bad in [
    "", ok + ok, row(path + "test", folder), row(path, folder, "HTTP/1.1 403 Denied"),
    row(path, "<resourcetype/>"), row(path, "<displayname>folder</displayname>"),
    row(path, "<resourcetype><collection/><collection/></resourcetype>"),
    row(path, "<resourcetype><collection xmlns=\"urn:other\"/></resourcetype>"),
    row(path, "<resourcetype><other><collection/></other></resourcetype>"),
    row(path, folder, "HTTP/1.1 200 OK\nHTTP/1.1 403 Denied"),
    row(path, folder, "HTP/1.1 200"), row("/Cafe%CC%81/", folder),
    row(path + "?other", folder), row(path + "#f", folder), row("/Caf%C3%A9%2f", folder),
    row("https://example.invalid:8443" + path, folder),
    row("https://someone@example.invalid" + path, folder),
    row("http://example.invalid" + path, folder),
    row(path + "./", folder), row(path + "other/../", folder), row("../Caf%C3%A9/", folder),
    row(".", folder), row(path + "%2e/", folder), row(path + "child/.%2E/", folder),
  ] {
    #expect(throws: (any Error).self, "\(bad)") { try check(bad) }
  }
}

@Test func davPathFastCheckMatchesUnresolvedComponents() throws {
  let base = try #require(URL(string: webRoot))
  for lead in ["", "/", "/Caf%C3%A9/", webRoot, "/pastas/mais/"] {
    for item in [
      ".", "..", ".%2e", "%2E.", "%2e%2E", "%2e", "...", ".hidden", "%2Ehidden", "%252e",
      "A.abc", "file.ext", "a..", "a%2E", "%C3%A9", "name. ", "%2B", ".DS_Store",
    ] {
      for tail in ["", "/", "/outro/"] {
        let href = lead + item + tail
        let url = try #require(URL(string: href, relativeTo: base))
        let segments = url.relativePath.split(separator: "/")
        let expected = segments.contains { $0 == "." || $0 == ".." }
        #expect(DAVListing.containsDotSegment(href, source: url) == expected)
      }
    }
  }
}
