import Foundation
import Synchronization

struct GoogleDriveGrant: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  let bearer: String
  let expires: ContinuousClock.Instant
  var description: String { "GoogleDriveGrant" }
  var debugDescription: String { description }

  init(_ data: Data, started: ContinuousClock.Instant) throws {
    // Desktop clients can receive a refresh token. Never decode or retain
    // that field. The mount uses a completely separate read-only account.
    struct Reply: Decodable {
      let accessToken, tokenType, scope: String
      let expiresIn: Int

      enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case scope
      }
    }
    guard data.count <= CloudConsent.responseLimit,
      let reply = try? JSONDecoder().decode(Reply.self, from: data),
      reply.tokenType.lowercased() == "bearer",
      reply.accessToken.utf8.count <= 16384,
      reply.accessToken.wholeMatch(of: /[a-zA-Z0-9._~+\/\-]+=*/) != nil,
      reply.scope == GoogleDriveBrowser.scope, (90...86400).contains(reply.expiresIn)
    else { throw CloudIdentity.unverified }
    bearer = reply.accessToken
    expires = started.advanced(by: .seconds(reply.expiresIn - 60))
  }

  func check(at now: ContinuousClock.Instant = .now) throws {
    try Task.checkCancellation()
    guard now < expires else {
      throw Failure(L("O acesso ao Google Drive expirou. Autorize novamente."), 401)
    }
  }
}

package final class GoogleDriveCopyAccess: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  package var description: String { "GoogleDriveCopyAccess" }
  package var debugDescription: String { description }
  package var address: String { identity.address }
  package let application: String
  let identity: CloudIdentity
  let profile: Profile
  let api: GoogleDriveAPI
  let registrationDigest: Data
  private let grant: GoogleDriveGrant
  private let pinned: GoogleDriveCopyPermit.Check?
  private let used = Mutex(false)

  fileprivate init(
    grant: GoogleDriveGrant, client: GoogleDriveClient, api: GoogleDriveAPI, profile: Profile,
    identity: CloudIdentity,
    pinned: GoogleDriveCopyPermit.Check?
  ) {
    self.grant = grant
    self.application = client.id
    self.api = api
    self.registrationDigest = client.registrationDigest
    self.profile = profile
    self.identity = identity
    self.pinned = pinned
  }

  func claim(for account: Account, checking attempt: GoogleDriveCopyPermit.Check? = nil) throws
    -> GoogleDriveGrant
  {
    guard
      used.withLock({ used in
        defer { used = true }
        return !used
      }), account.profile == profile, pinned == attempt,
      try account.googleDriveCopyIdentity() == identity
    else { throw CloudIdentity.unverified }
    try attempt?.validate(identity, profile: profile, client: application)
    try grant.check()
    return grant
  }
}

extension GoogleDriveCopyAccess {
  package static func authorize(
    _ client: GoogleDriveClient, for selected: Account,
    checking attempt: GoogleDriveCopyPermit.Check? = nil,
    open: @MainActor @Sendable (URL) -> Bool,
    current: @MainActor @Sendable () async throws -> Account
  )
    async throws -> GoogleDriveCopyAccess
  {
    let identity = try selected.googleDriveCopyIdentity()
    try attempt?.validate(identity, profile: selected.profile, client: client.id)
    let answer = try await GoogleDriveBrowser(client).authorize(open: open)
    let account = try await current()
    try Task.checkCancellation()
    guard account.profile == selected.profile,
      try account.googleDriveCopyIdentity() == identity
    else { throw CloudIdentity.unverified }
    return try await exchange(
      answer, client: client, for: account, checking: attempt, using: CloudIdentityRequest.fetch)
  }

  static func exchange(
    _ answer: GoogleDriveBrowser.Answer, client: GoogleDriveClient, for account: Account,
    checking attempt: GoogleDriveCopyPermit.Check? = nil, api: GoogleDriveAPI = .google,
    using response: CloudConsent.Response
  ) async throws -> GoogleDriveCopyAccess {
    try Task.checkCancellation()
    let expected = try account.googleDriveCopyIdentity()
    try attempt?.validate(expected, profile: account.profile, client: client.id)
    var request = URLRequest(
      url: URL(string: "https://oauth2.googleapis.com/token")!,
      cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let form = client.fields(for: answer).map { escape($0.0) + "=" + escape($0.1) }.joined(
      separator: "&")
    request.httpBody = Data(form.utf8)
    let started = ContinuousClock.now
    do {
      let grant = try GoogleDriveGrant(await response(request), started: started)
      try grant.check()
      let actual = try await CloudConsent(googleCopy: grant).identify(with: response)
      guard expected.sameAccount(as: actual),
        actual.address.utf8.elementsEqual(expected.address.utf8)
      else { throw CloudIdentity.unverified }
      try grant.check()
      return GoogleDriveCopyAccess(
        grant: grant, client: client, api: api, profile: account.profile, identity: actual,
        pinned: attempt)
    } catch {
      try Task.checkCancellation()
      throw CloudIdentity.unverified
    }
  }
}

#if DEBUG
  extension GoogleDriveCopyAccess {
    /// Drive consent for the application smoke test. This can talk only to
    /// the loopback fixture and requires the synthetic preview identity.
    package static func preview(
      _ client: GoogleDriveClient, for account: Account,
      checking attempt: GoogleDriveCopyPermit.Check?, scenario: String, port: UInt16
    ) async throws -> GoogleDriveCopyAccess {
      let identity = try account.googleDriveCopyIdentity()
      guard port > 0, identity.subject == "test", identity.address == "teste@example.invalid",
        client.id == "123456789012-testclient.apps.googleusercontent.com",
        scenario.wholeMatch(of: /[a-z-]+/) != nil
      else { throw CloudIdentity.unverified }
      let answer = GoogleDriveBrowser.Answer(
        code: "synthetic", redirect: "http://127.0.0.1:\(port)/", verifier: "synthetic")
      return try await exchange(
        answer, client: client, for: account, checking: attempt, api: .loopback(port)
      ) { request in
        if request.httpMethod == "POST" {
          return try JSONSerialization.data(withJSONObject: [
            "access_token": "google-test." + scenario, "token_type": "Bearer",
            "expires_in": 3600, "scope": GoogleDriveBrowser.scope,
          ])
        }
        return try JSONSerialization.data(withJSONObject: [
          "user": ["permissionId": identity.subject, "emailAddress": identity.address]
        ])
      }
    }
  }
#endif
