import Foundation
import Synchronization

/// Public-client authorization. Dropbox displays the single-use code on
/// its own site. No client secret, callback server or clipboard access.
package final class DropboxLogin: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  package var description: String { "DropboxLogin" }
  package var debugDescription: String { description }
  static let scopes = "account_info.read files.metadata.read files.content.read"
  static let copyScopes = scopes + " files.content.write"
  private let forCopy: Bool
  private let copyFolder: DropboxCopyFolder?
  private let appKey: String
  private let verifier: String
  private let draft: Profile
  private let expected: CloudIdentity?
  private let used = Mutex(false)
  private let cancellation = DownloadControl()
  private let until: ContinuousClock.Instant
  package let authorizationURL: URL

  package static func acceptsAppKey(_ key: String) -> Bool {
    key.utf8.count <= 64 && key.wholeMatch(of: /[a-zA-Z0-9_-]{10,64}/) != nil
  }

  package convenience init(for account: Account, appKey: String) throws {
    try self.init(for: account, appKey: appKey, forCopy: false)
  }

  /// A write-capable grant must never become the volume's saved login.
  package convenience init(copyFor account: Account) throws {
    guard let key = account.dropboxAppKey else { throw CloudIdentity.unverified }
    try self.init(for: account, appKey: key, forCopy: true)
  }

  package static func prepareCopy(for account: Account) async throws -> DropboxLogin {
    guard let key = account.dropboxAppKey else { throw CloudIdentity.unverified }
    let folder = try await DropboxCopyFolder.resolve(for: account, writing: true)
    return try DropboxLogin(for: account, appKey: key, forCopy: true, folder: folder)
  }

  private init(
    for account: Account, appKey: String, forCopy: Bool, folder: DropboxCopyFolder? = nil
  ) throws {
    if forCopy {
      _ = try account.dropboxCopyIdentity()
      try DropboxCopyFolder.require(folder, for: account.profile)
    }
    copyFolder = folder
    self.forCopy = forCopy
    guard account.maySignIn, account.profile.kind == .dropbox, Self.acceptsAppKey(appKey),
      account.loginExpectation == nil || account.loginExpectation?.appKey == appKey
    else {
      throw CloudIdentity.unverified
    }
    try account.loginExpectation?.validate()
    let verifier = try BrowserProof.random()
    let challenge = BrowserProof.challenge(verifier)
    var url = URLComponents(string: "https://www.dropbox.com/oauth2/authorize")!
    url.queryItems = [
      URLQueryItem(name: "client_id", value: appKey),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "token_access_type", value: forCopy ? "online" : "offline"),
      URLQueryItem(name: "scope", value: forCopy ? Self.copyScopes : Self.scopes),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "code_challenge", value: challenge),
    ]
    guard let destination = url.url else { throw CloudIdentity.unverified }
    self.appKey = appKey
    self.verifier = verifier
    draft = account.profile
    expected = account.loginExpectation
    authorizationURL = destination
    until = .now.advanced(by: .seconds(600))
  }

  package func cancel() { cancellation.cancel() }

  package func finish(_ code: String, for draft: Account) async throws -> CloudApproval {
    try await finish(code, for: draft, api: .service)
  }

  func finish(
    _ input: String, for account: Account, api: DropboxAPI,
    now: ContinuousClock.Instant = .now
  ) async throws -> CloudApproval {
    guard !forCopy else { throw CloudIdentity.unverified }
    let (grant, identity) = try await exchange(input, for: account, api: api, now: now)
    guard let refresh = grant.refresh else { throw CloudIdentity.unverified }
    let access = DropboxAccess(owner: draft.id, identity: identity, refresh: refresh, api: api)
    access.cache.seed(grant.lease)
    return try CloudApproval(account, dropbox: access)
  }

  package func approveCopy(_ code: String, for account: Account) async throws -> DropboxCopyPermit {
    guard forCopy, let access = account.dropboxAccess else { throw CloudIdentity.unverified }
    let original = try account.dropboxCopyIdentity()
    let (grant, identity) = try await exchange(code, for: account, api: access.api, now: .now)
    guard grant.refresh == nil, identity.sameAccount(as: original),
      identity.address == original.address
    else { throw CloudApproval.wrongAccount }
    return DropboxCopyPermit(
      profile: draft, identity: identity, lease: grant.lease, api: access.api, folder: copyFolder)
  }

  private func exchange(
    _ input: String, for account: Account, api: DropboxAPI, now: ContinuousClock.Instant
  )
    async throws -> (DropboxGrant, CloudIdentity)
  {
    try cancellation.checkCancelled()
    guard
      used.withLock({ old in
        defer { old = true }
        return !old
      }),
      now < until, account.maySignIn, account.profile == draft,
      account.profile.root.utf8.elementsEqual(draft.root.utf8),
      account.loginExpectation == expected, input.utf8.count <= 2048
    else {
      throw CloudIdentity.unverified
    }
    let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !code.isEmpty, code.utf8.allSatisfy({ (33...126).contains($0) }), !code.contains("://")
    else {
      throw Self.invalidCode
    }
    // A login can also be cancelled directly when its sheet is dismissed.
    // Withdraw it while queued as well as during the token exchange.
    return try await DownloadControl.interruptibleRead(cancellation) { [self] in
      try await CloudCopyTransfers.dropboxConsent.run(for: draft.id) { [self] control in
        guard ContinuousClock.now < until else { throw Self.invalidCode }
        let http = try DropboxHTTP(api, control: control)
        let data: Data
        do {
          data = try http.grant([
            ("grant_type", "authorization_code"), ("client_id", appKey),
            ("code", code), ("code_verifier", verifier),
          ])
        } catch let problem as Failure where problem.status == 401 {
          throw Self.invalidCode
        }
        try control.checkCancelled()
        let grant = try DropboxGrant(data, initial: true, forCopy: forCopy)
        guard let id = grant.subject else {
          throw CloudIdentity.unverified
        }
        let identity = try grant.identify(http, appKey: appKey, subject: id)
        try control.checkCancelled()
        if let copyFolder {
          guard let expected, identity.sameAccount(as: expected),
            identity.address == expected.address
          else { throw CloudApproval.wrongAccount }
          try copyFolder.check(via: http, using: .oneTime(grant.lease), writing: true)
          try control.checkCancelled()
        }
        guard ContinuousClock.now < until else { throw Self.invalidCode }
        return (grant, identity)
      }
    }
  }

  static var invalidCode: Failure {
    Failure(L("O código do Dropbox é inválido ou expirou. Comece outro login."), 401)
  }
}

struct DropboxLease: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  let id = UUID()
  let bearer: String
  let expires: ContinuousClock.Instant
  var description: String { "DropboxLease" }
  var debugDescription: String { description }
}

struct DropboxGrant: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String { "DropboxGrant" }
  var debugDescription: String { description }
  let lease: DropboxLease
  let refresh: String?
  let subject: String?

  private struct Reply: Decodable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int
    let scope: String?
    let refreshToken: String?
    let accountId: String?
  }

  init(_ data: Data, initial: Bool, forCopy: Bool = false) throws {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let reply = try? decoder.decode(Reply.self, from: data),
      reply.tokenType.lowercased() == "bearer", reply.accessToken.utf8.count <= 16384,
      reply.accessToken.wholeMatch(of: /[A-Za-z0-9._~+\/-]+=*/) != nil,
      (1...604800).contains(reply.expiresIn),
      !forCopy || initial,
      !initial
        || (reply.scope != nil && reply.accountId != nil && (reply.refreshToken == nil) == forCopy)
    else { throw CloudIdentity.unverified }
    if let scope = reply.scope {
      let scopes = scope.split(separator: " ")
      let requested = (forCopy ? DropboxLogin.copyScopes : DropboxLogin.scopes).split(
        separator: " ")
      guard scopes.count == requested.count, Set(scopes) == Set(requested) else {
        if forCopy { throw DropboxCopyPermit.denied }
        throw DropboxHTTP.denied
      }
    }
    if let refresh = reply.refreshToken, !DropboxAccess.validRefresh(refresh) {
      throw CloudIdentity.unverified
    }
    refresh = reply.refreshToken
    subject = reply.accountId
    lease = DropboxLease(
      bearer: reply.accessToken,
      expires: .now.advanced(by: .seconds(reply.expiresIn - min(60, reply.expiresIn / 4))))
  }

  func identify(_ http: DropboxHTTP, appKey: String, subject expected: String) throws
    -> CloudIdentity
  {
    struct User: Decodable {
      let email: String, accountId: String, emailVerified: Bool
      let disabled: Bool?
    }
    guard subject == nil || subject?.utf8.elementsEqual(expected.utf8) == true else {
      throw CloudApproval.wrongAccount
    }
    let data = try http.get(.identity, bearer: lease.bearer)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let user = try? decoder.decode(User.self, from: data), user.emailVerified,
      user.disabled != true,
      user.accountId.utf8.elementsEqual(expected.utf8)
    else { throw CloudIdentity.unverified }
    let identity = CloudIdentity(
      provider: .dropbox, subject: user.accountId, address: user.email, drive: nil, appKey: appKey)
    try identity.validate()
    return identity
  }
}
