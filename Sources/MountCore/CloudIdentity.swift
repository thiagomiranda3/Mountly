import Foundation

extension Provider {
  package var supportsBrowserLogin: Bool { supportsRcloneLogin || self == .dropbox }
  var supportsRcloneLogin: Bool { self == .drive || self == .onedrive }

  static let oneDriveLoginScopes = "Files.Read User.Read offline_access"
  // Used only to locate libraries. This temporary request never asks
  // for offline access and cannot authenticate a saved connection.
  static let siteLookupScopes = "Files.Read User.Read Sites.Read.All"
  static let libraryLoginScopes = "Files.Read.All User.Read offline_access"
  static let googleLoginScope = "drive.readonly"

  /// These parameters are never added to an existing remote. Pin the
  /// minimum provider-specific scopes before the browser is launched.
  var loginParameters: [String] {
    switch self {
    case .drive:
      [
        "scope", Self.googleLoginScope, "config_shared_client_id", "true",
        "config_change_team_drive",
        "false",
      ]
    case .onedrive:
      ["access_scopes", Self.oneDriveLoginScopes, "config_type", "onedrive"]
    default: []
    }
  }
}

struct CloudIdentity: Codable, Sendable, Equatable {
  let provider: Provider
  let subject: String
  let address: String
  let drive: String?
  var homeKind: OneDriveKind? = nil
  var library: SharePointLibrary? = nil
  var appKey: String? = nil

  static var unverified: Failure {
    Failure(L("Não foi possível confirmar a identidade da conta. Tente entrar novamente."))
  }

  func sameAccount(as other: CloudIdentity) -> Bool {
    provider == other.provider && subject.utf8.elementsEqual(other.subject.utf8)
      && (drive ?? "").utf8.elementsEqual((other.drive ?? "").utf8)
      && (library == nil) == (other.library == nil)
      && appKey == other.appKey
      && (homeKind == nil || other.homeKind == nil || homeKind == other.homeKind)
  }

  private static func visible(_ text: String, maximum: Int) -> Bool {
    !text.isEmpty && text.utf8.count <= maximum
      && text.unicodeScalars.allSatisfy {
        !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint
          && !CharacterSet.controlCharacters.contains($0)
      }
  }

  func validate() throws {
    let parts = address.split(separator: "@", omittingEmptySubsequences: false)
    guard provider.supportsBrowserLogin, Self.visible(subject, maximum: 512),
      Self.visible(address, maximum: 320), parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
      provider == .onedrive ? Self.visible(drive ?? "", maximum: 512) : drive == nil
    else { throw Self.unverified }
    if provider == .dropbox {
      guard let appKey, DropboxLogin.acceptsAppKey(appKey),
        subject.wholeMatch(of: /dbid:[a-zA-Z0-9_-]{8,128}/) != nil
      else { throw Self.unverified }
    } else if appKey != nil {
      throw Self.unverified
    }
    if let library {
      guard provider == .onedrive, homeKind == nil, SharePointID(drive ?? "") != nil else {
        throw Self.unverified
      }
      try library.validate()
    } else if provider != .onedrive && homeKind != nil {
      throw Self.unverified
    }
  }
}

/// Transient, restricted to a brand-new private login. No standard rclone
/// config, authorization link or server response is ever displayed or logged.
struct CloudConsent: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  typealias Response = @Sendable (URLRequest) async throws -> Data
  private static let google = URL(
    string: "https://www.googleapis.com/drive/v3/about?fields=user(permissionId,emailAddress)")!
  private static let microsoft = URL(
    string: "https://graph.microsoft.com/v1.0/me?$select=id,mail,userPrincipalName")!
  private static let home = URL(
    string: "https://graph.microsoft.com/v1.0/me/drive?$select=id,driveType")!
  static let responseLimit = 32 << 10
  private let bearer: String
  private let provider: Provider
  private let driveID: String?
  private let driveType: String?
  private let library: SharePointID?
  private let siteLookup: Bool
  var description: String { "CloudConsent" }
  var debugDescription: String { description }

  // Reuse the same identity endpoint and response validation as the
  // read-only Google login. The copying grant never enters its config.
  init(googleCopy grant: GoogleDriveGrant) {
    provider = .drive
    bearer = grant.bearer
    driveID = nil
    driveType = nil
    library = nil
    siteLookup = false
  }

  private struct Token: Decodable {
    let tokenType: String, accessToken: String
  }

  init(
    _ data: Data, remote: String, provider: Provider, library: SharePointID? = nil,
    siteLookup: Bool = false
  ) throws {
    guard library == nil || provider == .onedrive,
      !siteLookup || (provider == .onedrive && library == nil)
    else { throw CloudIdentity.unverified }
    self.library = library
    self.siteLookup = siteLookup
    let decoder = JSONDecoder()
    guard provider.supportsRcloneLogin, !data.isEmpty, data.count <= 128 << 10,
      let settings = try? decoder.decode([String: [String: String]].self, from: data),
      settings.count == 1, settings.keys.first?.utf8.elementsEqual(remote.utf8) == true,
      let entry = settings[remote], entry["type"] == provider.rcloneType, let token = entry["token"]
    else { throw CloudIdentity.unverified }
    var allowed: Set<String> = ["type", "token"]
    if provider == .drive {
      allowed.formUnion(["scope", "team_drive", "root_folder_id"])
      guard entry["scope"] == Provider.googleLoginScope, (entry["team_drive"] ?? "").isEmpty,
        (entry["root_folder_id"] ?? "").isEmpty
      else { throw CloudIdentity.unverified }
    } else {
      allowed.formUnion(["access_scopes", "drive_id", "drive_type"])
      guard let id = entry["drive_id"], !id.isEmpty, id.utf8.count <= 512,
        let type = entry["drive_type"]
      else { throw CloudIdentity.unverified }
      if let library {
        guard entry["access_scopes"] == Provider.libraryLoginScopes,
          type == "documentLibrary", id.utf8.elementsEqual(library.value.utf8)
        else { throw CloudIdentity.unverified }
      } else if siteLookup {
        guard entry["access_scopes"] == Provider.siteLookupScopes,
          type == CloudIdentity.OneDriveKind.business.rawValue
        else { throw CloudIdentity.unverified }
      } else {
        guard entry["access_scopes"] == Provider.oneDriveLoginScopes,
          CloudIdentity.OneDriveKind(rawValue: type) != nil
        else { throw CloudIdentity.unverified }
      }
    }
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard Set(entry.keys).isSubset(of: allowed),
      let grant = try? decoder.decode(Token.self, from: Data(token.utf8)),
      grant.tokenType.lowercased() == "bearer", grant.accessToken.utf8.count <= 16384,
      grant.accessToken.wholeMatch(of: /[a-zA-Z0-9._~+\/-]+=*/) != nil
    else { throw CloudIdentity.unverified }
    bearer = grant.accessToken
    self.provider = provider
    driveID = entry["drive_id"]
    driveType = entry["drive_type"]
  }

  private func read<T: Decodable>(_ type: T.Type, from url: URL, with response: Response)
    async throws -> T
  {
    try Task.checkCancellation()
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpShouldHandleCookies = false
    let data = try await response(request)
    try Task.checkCancellation()
    guard data.count <= Self.responseLimit else { throw CloudIdentity.unverified }
    return try JSONDecoder().decode(type, from: data)
  }

  private struct About: Decodable {
    struct Person: Decodable { let permissionId: String, emailAddress: String }
    let user: Person
  }
  private struct Person: Decodable {
    let id: String
    let mail: String?
    let userPrincipalName: String?
  }
  private struct Drive: Decodable {
    let id: String, driveType: String
    let name: String?
    let webUrl: String?
  }

  func catalog(at site: SharePointSite, with response: Response) async throws -> SharePointCatalog {
    guard siteLookup else { throw CloudIdentity.unverified }
    let user = try await identity(with: response)
    let details = try await read(
      SharePointSite.Details.self, from: site.metadataURL, with: response)
    return try await SharePointCatalog.load(for: user, at: site, details: details) { url in
      try await read(SharePointCatalog.Page.self, from: url, with: response)
    }
  }

  func identify(with response: Response = CloudIdentityRequest.fetch) async throws -> CloudIdentity
  {
    guard !siteLookup else { throw CloudIdentity.unverified }
    return try await identity(with: response)
  }

  private func identity(with response: Response) async throws -> CloudIdentity {
    do {
      let identity: CloudIdentity
      switch provider {
      case .drive:
        let user = try await read(About.self, from: Self.google, with: response).user
        identity = CloudIdentity(
          provider: provider, subject: user.permissionId, address: user.emailAddress, drive: nil)
      case .onedrive:
        let person = try await read(Person.self, from: Self.microsoft, with: response)
        let drive = try await read(
          Drive.self, from: library?.metadataURL ?? Self.home, with: response)
        guard let id = driveID, drive.id.utf8.elementsEqual(id.utf8), drive.driveType == driveType
        else { throw CloudIdentity.unverified }
        let address = person.mail ?? person.userPrincipalName ?? ""
        let details: SharePointLibrary?
        if library != nil {
          guard let name = drive.name, let url = drive.webUrl else {
            throw CloudIdentity.unverified
          }
          details = try SharePointLibrary(name: name, webURL: url)
        } else {
          details = nil
        }
        identity = CloudIdentity(
          provider: provider, subject: person.id, address: address, drive: id,
          homeKind: CloudIdentity.OneDriveKind(rawValue: drive.driveType), library: details)
      default: throw CloudIdentity.unverified
      }
      try identity.validate()
      return identity
    } catch {
      try Task.checkCancellation()
      if siteLookup, error is CloudIdentityRequest.Denied { throw error }
      if library != nil, error is CloudIdentityRequest.Denied { throw SharePointID.denied }
      throw CloudIdentity.unverified
    }
  }
}

/// Identity responses stay in a small memory buffer, without shared cookies,
/// credentials, on-disk caches or redirects.
final class CloudIdentityRequest: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  struct Denied: Error {}

  static func fetch(_ request: URLRequest) async throws -> Data {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = 20
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let (bytes, result) = try await session.bytes(for: request, delegate: CloudIdentityRequest())
    guard let result = result as? HTTPURLResponse, result.url == request.url else {
      throw CloudIdentity.unverified
    }
    if result.statusCode == 403 { throw Denied() }
    guard result.statusCode == 200, result.mimeType == "application/json",
      result.expectedContentLength <= CloudConsent.responseLimit
    else { throw CloudIdentity.unverified }
    var data = Data()
    for try await byte in bytes {
      guard data.count < CloudConsent.responseLimit else { throw CloudIdentity.unverified }
      data.append(byte)
    }
    return data
  }
}
