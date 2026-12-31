import Foundation
import Synchronization

/// A single interactive consent, bound to the selected OneDrive connection.
/// The mount keeps its existing reader, including after the app restarts.
package final class OneDriveCopyLogin: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  package var description: String { "OneDriveCopyLogin" }
  package var debugDescription: String { description }
  package static let scheme = "msauth.io.github.thiagomiranda3.Mountly"
  package static let callback = scheme + "://auth"
  static let scopes = "User.Read Files.ReadWrite.AppFolder"
  static let worker = DispatchQueue(label: "Mountly.onedrive.consent", qos: .userInitiated)
  package let authorizationURL: URL
  private let application: String
  private let pinned: OneDriveCopyPermit.Check?
  private let account: CloudIdentity
  private let profile: Profile
  private let state: String
  private let verifier: String
  private let deadline: ContinuousClock.Instant
  private let used = Mutex(false)

  package static func accepts(_ value: String) -> Bool {
    guard let id = UUID(uuidString: value) else { return false }
    return value.uppercased() == id.uuidString
      && id.uuidString != "00000000-0000-0000-0000-000000000000"
  }

  package init(for source: Account, clientID: String, checking: OneDriveCopyPermit.Check? = nil)
    throws
  {
    guard Self.accepts(clientID) else { throw CloudIdentity.unverified }
    account = try source.oneDriveCopyIdentity()
    profile = source.profile
    application = clientID.lowercased()
    try checking?.validate(account, profile: profile, client: application)
    pinned = checking
    state = try BrowserProof.random()
    verifier = try BrowserProof.random()
    deadline = .now.advanced(by: .seconds(600))
    var url = URLComponents(
      string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!
    url.queryItems = [
      URLQueryItem(name: "client_id", value: application),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "redirect_uri", value: Self.callback),
      URLQueryItem(name: "response_mode", value: "query"),
      URLQueryItem(name: "scope", value: Self.scopes),
      URLQueryItem(name: "prompt", value: "select_account"),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "code_challenge", value: BrowserProof.challenge(verifier)),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
    ]
    guard let authorization = url.url else { throw CloudIdentity.unverified }
    authorizationURL = authorization
  }

  func consume(_ reply: URL, for source: Account, at time: ContinuousClock.Instant) throws -> String
  {
    guard
      used.withLock({ previous in
        defer { previous = true }
        return !previous
      }), time < deadline, profile == source.profile, try source.oneDriveCopyIdentity() == account,
      reply.absoluteString.utf8.count <= 16384,
      let parts = URLComponents(url: reply, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == Self.scheme.lowercased(), parts.percentEncodedHost == "auth",
      parts.user == nil, parts.password == nil, parts.port == nil,
      parts.path.isEmpty, parts.fragment == nil, let fields = parts.queryItems,
      !fields.contains(where: { $0.name == "error" || $0.name == "access_token" })
    else { throw CloudIdentity.unverified }
    let states = fields.filter { $0.name == "state" }
    let codes = fields.filter { $0.name == "code" }
    guard states.count == 1, states.first?.value == state,
      codes.count == 1, let code = codes.first?.value, !code.isEmpty, code.utf8.count <= 8192,
      code.utf8.allSatisfy({ 33...126 ~= $0 })
    else { throw CloudIdentity.unverified }
    return code
  }

  package func approve(_ callback: URL, for source: Account) async throws -> OneDriveCopyPermit {
    try await approve(callback, for: source, via: .microsoft)
  }

  #if DEBUG
    package func previewApproval(code: String, for source: Account, port: UInt16) async throws
      -> OneDriveCopyPermit
    {
      guard port > 0, account.subject == "test", account.address == "teste@example.invalid",
        account.drive == "Test", code.wholeMatch(of: /[a-z-]+/) != nil,
        let url = URL(string: Self.callback + "?code=" + code + "&state=" + state)
      else { throw CloudIdentity.unverified }
      return try await approve(url, for: source, via: .loopback(port))
    }
  #endif

  func approve(_ callback: URL, for source: Account, via api: OneDriveAPI) async throws
    -> OneDriveCopyPermit
  {
    let code = try consume(callback, for: source, at: .now)
    let control = DownloadControl()
    return try await withTaskCancellationHandler {
      try await RecoveryIO.readCopy(on: Self.worker) { [self] in
        try control.checkCancelled()
        guard let drive = account.drive, ContinuousClock.now < deadline else {
          throw CloudIdentity.unverified
        }
        let service = OneDriveHTTP(api: api, control: control, bandwidth: profile.bandwidth)
        let started = ContinuousClock.now
        let data = try service.grant([
          ("client_id", application), ("grant_type", "authorization_code"),
          ("code", code), ("redirect_uri", Self.callback),
          ("scope", Self.scopes), ("code_verifier", verifier),
        ])
        let access = try OneDriveGrant(data, at: started)
        struct User: Decodable {
          let id: String
          let mail, userPrincipalName: String?
        }
        let person = try service.graph(
          "/me?$select=id,mail,userPrincipalName", bearer: access.bearer
        ).require()
        guard let user = try? JSONDecoder().decode(User.self, from: person),
          user.id.utf8.elementsEqual(account.subject.utf8),
          let address = user.mail ?? user.userPrincipalName,
          address.utf8.elementsEqual(account.address.utf8)
        else { throw CloudIdentity.unverified }

        try access.check()
        let folder: OneDriveDirectory
        if let pinned {
          // Looking up approot would create a new folder after deletion.
          // Reuse only the identifier checked before the uncertain PUT.
          try pinned.destination.checkDirectory(service, access)
          folder = pinned.destination.directory
        } else {
          folder = try service.appFolder(on: drive, bearer: access.bearer)
        }
        try control.checkCancelled()
        return OneDriveCopyPermit(
          profile: profile, account: account, application: application,
          grant: access, directory: folder, api: api, pinned: pinned)
      }
    } onCancel: {
      control.cancel()
    }
  }
}

struct OneDriveGrant: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  var description: String { "OneDriveGrant" }
  var debugDescription: String { description }
  let bearer: String
  let expires: ContinuousClock.Instant

  init(_ data: Data, at start: ContinuousClock.Instant) throws {
    struct Token: Decodable {
      let accessToken, tokenType, scope: String
      let expiresIn: Int
      let refreshToken: String?
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard data.count <= 64 << 10, let reply = try? decoder.decode(Token.self, from: data),
      reply.tokenType.lowercased() == "bearer", reply.refreshToken == nil,
      reply.accessToken.utf8.count <= 16384,
      reply.accessToken.wholeMatch(of: /[a-zA-Z0-9._~+\/\-]+=*/) != nil,
      (90...172800).contains(reply.expiresIn)
    else { throw CloudIdentity.unverified }
    let prefix = "https://graph.microsoft.com/"
    let scopes = Set(
      reply.scope.split(separator: " ").map {
        $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : String($0)
      })
    let required = Set(OneDriveCopyLogin.scopes.split(separator: " ").map(String.init))
    guard required.isSubset(of: scopes),
      scopes.isSubset(of: required.union(["openid", "profile", "email"]))
    else { throw OneDriveIssue.denied }
    bearer = reply.accessToken
    expires = start.advanced(by: .seconds(reply.expiresIn - 60))
  }

  func check() throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < expires else { throw OneDriveIssue.expired }
  }
}

extension OneDriveHTTP {
  func appFolder(on drive: String, bearer: String) throws -> OneDriveDirectory {
    guard OneDriveDirectory.identifier(drive) else { throw OneDriveIssue.invalid }
    let path = "/drives/" + escape(drive) + "/special/approot"
    let data = try graph(path, bearer: bearer).require()
    return try OneDriveDirectory(data, drive: drive)
  }
}
