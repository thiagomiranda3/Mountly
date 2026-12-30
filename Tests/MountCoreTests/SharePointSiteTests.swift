import Foundation
import Synchronization
import Testing

@testable import MountCore

private enum SiteSample {
  static let url = "https://contoso.sharepoint.com/sites/Project"
  static let id =
    "contoso.sharepoint.com,abc09a13-4628-4c3b-9c2a-b654cc4423db,a2de2d83-c482-4e6f-9f95-8d15cba7b2f1"
  static let drive = "b!Sample_Library_000000001"
  static let other = "b!Sample_Library_000000002"
  static let page = "https://graph.microsoft.com/v1.0/sites/" + id + "/drives"
  static let next = page + "?$skiptoken=A%2Btest%2F%3D"
  static let summary = SharePointSite.Details(id: id, webUrl: url)
  static let identity = CloudIdentity(
    provider: .onedrive, subject: "sample", address: "example@contoso.invalid", drive: "home",
    homeKind: .business)
  static func approval(_ name: String = "New", overrides: [String: String] = [:]) throws -> Data {
    let entry = [
      "type": "onedrive", "access_scopes": "Files.Read User.Read Sites.Read.All",
      "drive_id": "home", "drive_type": "business",
      "token": #"{"access_token":"sample-only","token_type":"Bearer"}"#,
    ]
    return try JSONEncoder().encode([name: entry.merging(overrides) { _, v in v }])
  }
  static func item(_ id: String = drive, _ name: String = "Documents", at origin: String = url)
    -> SharePointCatalog.Page.Row
  {
    .init(id: id, driveType: "documentLibrary", name: name, webUrl: origin + "/" + name)
  }

  static func response(_ request: URLRequest) throws -> Data {
    let endpoint = try #require(request.url)
    try #require(endpoint.scheme == "https" && endpoint.host == "graph.microsoft.com")
    #expect(
      request.httpMethod == "GET" && request.httpBody == nil && !request.httpShouldHandleCookies)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sample-only")
    switch endpoint.path {
    case "/v1.0/me":
      return Data(#"{"id":"sample","userPrincipalName":"example@contoso.invalid"}"#.utf8)
    case "/v1.0/me/drive": return Data(#"{"id":"home","driveType":"business"}"#.utf8)
    case "/v1.0/sites/contoso.sharepoint.com:/sites/Project":
      return try JSONEncoder().encode(["id": id, "webUrl": url])
    case "/v1.0/sites/" + id + "/drives":
      if endpoint.absoluteString == next {
        return Data(
          #"{"value":[{"id":"\#(other)","driveType":"documentLibrary","name":"Alpha","webUrl":"\#(url)/Alpha"}]}"#
            .utf8)
      }
      try #require(endpoint.absoluteString == page + "?$select=id,name,driveType,webUrl&$top=12")
      return Data(
        #"{"value":[{"id":"\#(drive)","driveType":"documentLibrary","name":"Documents","webUrl":"\#(url)/Shared%20Documents"}],"@odata.nextLink":"\#(next)"}"#
          .utf8)
    default: throw CloudIdentity.unverified
    }
  }
}

@Test func sharePointSiteOnlyAcceptsSiteAddresses() throws {
  let site = try #require(SharePointSite("  " + SiteSample.url + "/\n"))
  #expect(site.location == "contoso.sharepoint.com/sites/Project")
  #expect(!String(reflecting: site).contains("contoso"))
  #expect(
    SharePointSite("https://contoso.sharepoint.com/teams/Projetos%20T%C3%A9cnicos")?.location
      == "contoso.sharepoint.com/teams/Projetos Técnicos")
  for bad in [
    "http://contoso.sharepoint.com/sites/X", "https://example.invalid/sites/X",
    "https://contoso.sharepoint.com.example.invalid/sites/X",
    "https://user@contoso.sharepoint.com/sites/X",
    "https://contoso.sharepoint.com:443/sites/X", "https://contoso.sharepoint.com/:f:/s/Example",
    SiteSample.url + "//", SiteSample.url + "/library/item", SiteSample.url + "?q=abc",
    SiteSample.url + "#name",
    SiteSample.url + "%2fitem", SiteSample.url + "%252fitem", SiteSample.url + "%5Citem",
    SiteSample.url + "%00",
    "https://contoso.sharepoint.com/sites/%2E%2E", SiteSample.url + "%E2%80%AE",
  ] {
    #expect(SharePointSite(bad) == nil)
  }
}

@Test func sharePointSiteTemporaryGrantCannotBecomeASavedConnection() async throws {
  let bytes = try SiteSample.approval()
  let site = try #require(SharePointSite(SiteSample.url))
  let consent = try CloudConsent(bytes, remote: "New", provider: .onedrive, siteLookup: true)
  #expect(throws: Failure.self) { _ = try CloudConsent(bytes, remote: "New", provider: .onedrive) }
  await #expect(throws: Failure.self) { _ = try await consent.identify(with: SiteSample.response) }
  let catalog = try await consent.catalog(at: site, with: SiteSample.response)
  #expect(catalog.choices.map(\.title) == ["Alpha", "Documents"])
  #expect(!String(reflecting: catalog).contains("contoso"))
  let choice = try #require(catalog.choices.last)
  #expect(choice.location == "contoso.sharepoint.com/sites/Project/Shared Documents")
  #expect(!String(describing: choice).contains("Documents"))
  let details = try SharePointLibrary(
    name: choice.title, webURL: SiteSample.url + "/Shared%20Documents")
  func matches(
    subject: String = "sample", drive: String = SiteSample.drive, library: SharePointLibrary? = nil
  ) -> Bool {
    choice.matches(
      CloudIdentity(
        provider: .onedrive, subject: subject, address: catalog.address, drive: drive,
        library: library ?? details))
  }
  #expect(matches())
  #expect(!matches(subject: "different"))
  #expect(!matches(drive: SiteSample.other))
  let moved = try SharePointLibrary(name: choice.title, webURL: SiteSample.url + "/Other")
  #expect(!matches(library: moved))
  for bad in [
    ["access_scopes": Provider.oneDriveLoginScopes], ["access_scopes": Provider.libraryLoginScopes],
    ["access_scopes": "Files.ReadWrite.All Sites.Read.All"], ["drive_type": "personal"],
    ["drive_type": "documentLibrary"],
  ] {
    #expect(throws: Failure.self) {
      _ = try CloudConsent(
        SiteSample.approval(overrides: bad), remote: "New", provider: .onedrive, siteLookup: true)
    }
  }
}

@Test func sharePointSiteRefusesLookalikeSitesAndForeignCursors() throws {
  let s = SiteSample.self
  let site = try #require(SharePointSite(s.url))
  let first = try site.drives(s.summary)
  for target in [s.url + "2", "https://other.sharepoint.com/sites/Project", s.url + "?x"] {
    #expect(throws: Failure.self) { _ = try site.drives(.init(id: s.id, webUrl: target)) }
  }
  for bad in [
    "contoso.sharepoint.com,not-a-site",
    "other.sharepoint.com" + s.id.dropFirst("contoso.sharepoint.com".count), s.id + "?key",
  ] {
    #expect(throws: Failure.self) { _ = try site.drives(.init(id: String(bad), webUrl: s.url)) }
  }
  for bad in [
    s.next.replacingOccurrences(of: "graph.microsoft.com", with: "other.example"),
    s.next.replacingOccurrences(of: "graph.microsoft.com", with: "graph.microsoft.com:443"),
    s.next.replacingOccurrences(of: "contoso", with: "other"), s.next + "#a",
    s.next + "&$skiptoken=2", s.next + "&$filter=x",
    s.next.replacingOccurrences(of: "https://", with: "https://user@"), s.page + "?$skiptoken=",
    s.page + "?$top=12", s.page + "?$skiptoken=" + String(repeating: "a", count: 8193),
  ] {
    #expect(throws: Failure.self) { _ = try SharePointSite.next(bad, from: first) }
  }
}

@Test func sharePointSiteDiscardsAllPagesOnErrorOrCancellation() async throws {
  let s = SiteSample.self
  let site = try #require(SharePointSite(s.url))
  let sentinel = s.item()
  for wrong in [
    sentinel, s.item(s.other), s.item(s.other, "Wrong", at: s.url + "2"),
    s.item(s.other, "Bad", at: "https://other.sharepoint.com/sites/Project"),
  ] {
    await #expect(throws: Failure.self) {
      _ = try await SharePointCatalog.load(for: s.identity, at: site, details: s.summary) { url in
        if url.absoluteString == s.next { return .init(value: [wrong], next: nil) }
        return .init(value: [sentinel], next: s.next)
      }
    }
  }
  let requests = Mutex(0)
  await #expect(throws: Failure.self) {
    _ = try await SharePointCatalog.load(for: s.identity, at: site, details: s.summary) { _ in
      requests.withLock { $0 += 1 }
      return .init(value: [], next: s.next)
    }
  }
  #expect(requests.withLock { $0 } == 2)
  await #expect(throws: CancellationError.self) {
    _ = try await Task {
      try await SharePointCatalog.load(for: s.identity, at: site, details: s.summary) { _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return .init(value: [sentinel], next: nil)
      }
    }.value
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func sharePointSiteUsesAnIsolatedShortLivedLookupBeforeGraph() async throws {
  let real = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let manager = FileManager.default
  try manager.createDirectory(
    at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? manager.removeItem(at: home) }
  let base = home.appending(path: "Private.noindex")
  var profile = Profile()
  profile.kind = .onedrive
  let draft = Account(profile)
  let site = try #require(SharePointSite(SiteSample.url))
  let helper = home.appending(path: "login")
  try manager.createSymbolicLink(at: home.appending(path: "real"), withDestinationURL: real)
  try SiteSample.approval(profile.loginRemote).write(to: home.appending(path: "response"))
  let script = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    test "$1" = "--config" && test "$2" = "$HOME/account.conf"
    test -z "${RCLONE_ONEDRIVE_DRIVE_ID:-}"
    conf="$2"
    shift 5
    if [ "$1" = config ] && [ "$2" = create ]; then
      test "$*" = "config create \#(profile.loginRemote) onedrive access_scopes Files.Read User.Read Sites.Read.All config_type onedrive config_is_local true --no-output"
      if [ -e refused ]; then echo "provider-diagnostic-private" >&2; exit 1; fi
      exec ./real --config "$conf" --password-command /bin/cat --ask-password=false config create "$3" local --no-output
    fi
    if [ "$*" = 'config dump' ]; then exec /bin/cat response; fi
    if [ "$1" = config ] && [ "$2" = encryption ]; then
      exec ./real --config "$conf" --password-command /bin/cat --ask-password=false "$@"
    fi
    exit 1
    """#
  try Data((script + "\n").utf8).write(to: helper)
  try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
  let result = try await CloudApproval.libraries(for: draft, at: site, binary: helper, base: base) {
    request in
    #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty)
    return try SiteSample.response(request)
  }
  #expect(result.choices.count == 2)
  #expect(draft.cloudAddress == nil)
  for denied in [true, false] {
    if !denied { try Data().write(to: home.appending(path: "refused")) }
    do {
      _ = try await CloudApproval.libraries(for: draft, at: site, binary: helper, base: base) {
        request in
        try #require(denied)
        if request.url == site.metadataURL { throw CloudIdentityRequest.Denied() }
        return try SiteSample.response(request)
      }
      Issue.record("Unexpected library list")
    } catch let error as Failure {
      #expect((error.status == 403) == denied)
      #expect(!error.message.contains("provider-diagnostic-private"))
      #expect(!error.message.contains("contoso"))
    }
    #expect(try manager.contentsOfDirectory(atPath: base.path).isEmpty)
  }
}

@Test func sharePointSiteReturnsTheCompleteCatalogOrFailsAtBounds() async throws {
  let s = SiteSample.self
  let site = try #require(SharePointSite(s.url))
  func read(_ pages: Int, extra: Bool = false) async throws -> SharePointCatalog {
    try await SharePointCatalog.load(for: s.identity, at: site, details: s.summary) { url in
      let index =
        Int(
          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "$skip" })?.value ?? "0") ?? -1
      try #require((0..<32).contains(index))
      let count = extra && index == pages - 1 ? 9 : 8
      let rows = (0..<count).map { offset in
        let suffix = String(index * 10 + offset)
        return s.item(s.drive + suffix, "Documents" + suffix)
      }
      let next = index + 1 == pages ? nil : s.page + "?$skip=" + String(index + 1)
      return .init(value: rows, next: next)
    }
  }
  let full = try await read(32)
  #expect(full.choices.count == 256)
  #expect(Set(full.choices.map(\.id)).count == 256)
  await #expect(throws: Failure.self) { _ = try await read(33) }
  await #expect(throws: Failure.self) { _ = try await read(32, extra: true) }
  let consent = try CloudConsent(s.approval(), remote: "New", provider: .onedrive, siteLookup: true)
  await #expect(throws: Failure.self) {
    _ = try await consent.catalog(at: site) { request in
      var response = try s.response(request)
      if request.url?.absoluteString == s.next {
        response.append(Data(repeating: 32, count: CloudConsent.responseLimit + 1 - response.count))
      }
      return response
    }
  }
}
