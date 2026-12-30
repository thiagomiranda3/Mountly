import Foundation

/// Accept a site home, not a sharing link. Never use the supplied host as
/// the authority of an authenticated request or forward its query string.
package struct SharePointSite: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  private static let graph = "https://graph.microsoft.com/v1.0/sites/"
  private let host: String
  private let path: String
  let metadataURL: URL
  package var description: String { "SharePointSite" }
  package var debugDescription: String { description }
  package var location: String { host + path }

  package init?(_ input: String) {
    guard input.utf8.count <= 1024 else { return nil }
    var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasSuffix("/") { text.removeLast() }
    guard let parts = URLComponents(string: text, encodingInvalidCharacters: false),
      let host = parts.host,
      host.lowercased().wholeMatch(of: /[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.sharepoint\.com/)
        != nil,
      text.utf8.elementsEqual(("https://" + host + parts.percentEncodedPath).utf8),
      !parts.percentEncodedPath.contains("//")
    else { return nil }
    let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count == 3, segments[0].isEmpty,
      ["sites", "teams"].contains(segments[1].lowercased()),
      let slug = segments[2].removingPercentEncoding,
      slug.utf8.count <= 256, slug != ".", slug != "..",
      !slug.hasPrefix(" "), !slug.hasSuffix(" "),
      slug.wholeMatch(of: /[\p{L}\p{N}\p{M}_. -]+/) != nil,
      slug.unicodeScalars.allSatisfy({ !$0.properties.isDefaultIgnorableCodePoint }),
      let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
      let metadata = URL(
        string: Self.graph + host.lowercased() + ":/" + segments[1] + "/" + encoded
          + "?$select=id,webUrl")
    else { return nil }
    self.host = host.lowercased()
    self.path = "/" + segments[1] + "/" + slug
    metadataURL = metadata
  }

  struct Details: Decodable { let id: String, webUrl: String }

  /// The response must resolve to the requested site. Keep the two GUIDs
  /// and tenant name together, even for similarly named team sites.
  func drives(_ info: Details) throws -> URL {
    let parts = info.id.split(separator: ",", omittingEmptySubsequences: false)
    guard let actual = Self(info.webUrl), actual.location.lowercased() == location.lowercased(),
      parts.count == 3, parts[0].lowercased() == host,
      parts.dropFirst().allSatisfy({ $0.utf8.count == 36 && UUID(uuidString: String($0)) != nil }),
      let url = URL(
        string: Self.graph + info.id + "/drives?$select=id,name,driveType,webUrl&$top=12")
    else { throw CloudIdentity.unverified }
    return url
  }

  /// Use the complete nextLink returned by Graph, but only on the very
  /// same drive collection and with the read-only paging parameters.
  static func next(_ text: String, from first: URL) throws -> URL {
    guard text.utf8.count <= 8192,
      let parts = URLComponents(string: text, encodingInvalidCharacters: false),
      parts.scheme == "https", parts.host == "graph.microsoft.com", parts.port == nil,
      parts.user == nil, parts.password == nil, parts.fragment == nil,
      parts.path.utf8.elementsEqual(first.path.utf8), let query = parts.queryItems,
      query.count <= 4, let url = parts.url, url.absoluteString.utf8.elementsEqual(text.utf8)
    else { throw CloudIdentity.unverified }
    var cursor = false
    var keys = Set<String>()
    for field in query {
      guard keys.insert(field.name).inserted, let value = field.value, !value.isEmpty else {
        throw CloudIdentity.unverified
      }
      switch field.name {
      case "$skiptoken", "$skip":
        guard !cursor else { throw CloudIdentity.unverified }
        cursor = true
      case "$select":
        guard value == "id,name,driveType,webUrl" else { throw CloudIdentity.unverified }
      case "$top":
        guard value == "12" else { throw CloudIdentity.unverified }
      default: throw CloudIdentity.unverified
      }
    }
    guard cursor else { throw CloudIdentity.unverified }
    return url
  }

  static var unavailable: Failure {
    Failure(
      L(
        "Não foi possível listar as bibliotecas. Confira o endereço do site e a conta corporativa ou use o ID da biblioteca."
      ))
  }
  static var denied: Failure {
    Failure(L("A organização recusou a consulta ao site. Tente pelo ID da biblioteca."), 403)
  }
}

/// Display metadata only. The discovery login has already been discarded
/// when this value reaches the window. A separate login confirms the drive.
package struct SharePointCatalog: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  package struct Choice: Identifiable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible
  {
    package let id = UUID()
    package let drive: SharePointID
    private let subject: String
    private let details: SharePointLibrary
    package var title: String { details.name }
    package var location: String { details.location }
    package var description: String { "SharePointCatalog.Choice" }
    package var debugDescription: String { description }

    fileprivate init(_ drive: SharePointID, _ identity: CloudIdentity, _ details: SharePointLibrary)
    {
      self.drive = drive
      self.subject = identity.subject
      self.details = details
    }

    func matches(_ confirmed: CloudIdentity) -> Bool {
      confirmed.provider == .onedrive && confirmed.subject.utf8.elementsEqual(subject.utf8)
        && confirmed.drive == drive.value && confirmed.library == details
    }
  }

  struct Page: Decodable {
    struct Row: Decodable {
      let id: String, driveType: String
      let name: String?, webUrl: String?
    }
    let value: [Row]
    let next: String?
    enum CodingKeys: String, CodingKey {
      case value
      case next = "@odata.nextLink"
    }
  }

  package let site: SharePointSite
  package let address: String
  package let choices: [Choice]
  package var description: String { "SharePointCatalog" }
  package var debugDescription: String { description }

  static func load(
    for identity: CloudIdentity, at site: SharePointSite, details: SharePointSite.Details,
    read: (URL) async throws -> Page
  ) async throws -> Self {
    try identity.validate()
    guard identity.provider == .onedrive, identity.homeKind == .business, identity.library == nil
    else { throw CloudIdentity.unverified }
    let first = try site.drives(details)
    var next: URL? = first
    var visited = Set<URL>()
    var ids = Set<String>()
    var locations = Set<String>()
    var choices = [Choice]()
    while let url = next {
      try Task.checkCancellation()
      guard visited.count < 32, visited.insert(url).inserted else { throw CloudIdentity.unverified }
      let page = try await read(url)
      try Task.checkCancellation()
      for result in page.value where result.driveType == "documentLibrary" {
        guard choices.count < 256, let id = SharePointID(result.id), id.value == result.id,
          let title = result.name, let web = result.webUrl
        else { throw CloudIdentity.unverified }
        let library = try SharePointLibrary(name: title, webURL: web)
        let location = library.location.lowercased()
        let root = site.location.lowercased() + "/"
        guard location.hasPrefix(root), location.count > root.count,
          ids.insert(id.value).inserted, locations.insert(location).inserted
        else { throw CloudIdentity.unverified }
        choices.append(Choice(id, identity, library))
      }
      next = try page.next.map { try SharePointSite.next($0, from: first) }
    }
    guard !choices.isEmpty else { throw CloudIdentity.unverified }
    choices.sort { lhs, rhs in
      let order = lhs.title.localizedStandardCompare(rhs.title)
      return order == .orderedSame ? lhs.location < rhs.location : order == .orderedAscending
    }
    return SharePointCatalog(site: site, address: identity.address, choices: choices)
  }
}

#if DEBUG
  extension SharePointCatalog {
    package static func preview(site: SharePointSite) async throws -> Self {
      let identity = CloudIdentity(
        provider: .onedrive, subject: "test", address: "teste@example.invalid", drive: "Test",
        homeKind: .business)
      let url = "https://exemplo.sharepoint.com/sites/Equipe"
      let id = "exemplo.sharepoint.com," + UUID().uuidString + "," + UUID().uuidString
      return try await Self.load(
        for: identity, at: site, details: .init(id: id, webUrl: url)
      ) { _ in
        Page(value: [
          .init(id: "b!Example_Library_12345", driveType: "documentLibrary", name: "Projetos",
                webUrl: url + "/Shared%20Documents"),
          .init(id: "b!Example_Library_99999", driveType: "documentLibrary", name: "Arquivos",
                webUrl: url + "/Arquivos"),
        ], next: nil)
      }
    }
  }
#endif
