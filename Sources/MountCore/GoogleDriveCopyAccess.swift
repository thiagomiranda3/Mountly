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
      let access_token, token_type, scope: String
      let expires_in: Int
    }
    guard data.count <= CloudConsent.responseLimit,
      let reply = try? JSONDecoder().decode(Reply.self, from: data),
      reply.token_type.lowercased() == "bearer",
      reply.access_token.utf8.count <= 16384,
      reply.access_token.wholeMatch(of: /[a-zA-Z0-9._~+\/\-]+=*/) != nil,
      reply.scope == GoogleDriveBrowser.scope, (90...86400).contains(reply.expires_in)
    else { throw CloudIdentity.unverified }
    bearer = reply.access_token
    expires = started.advanced(by: .seconds(reply.expires_in - 60))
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
  private let grant: GoogleDriveGrant
  private let used = Mutex(false)

  fileprivate init(
    grant: GoogleDriveGrant, application: String, profile: Profile, identity: CloudIdentity
  ) {
    self.grant = grant
    self.application = application
    self.profile = profile
    self.identity = identity
  }

  func claim(for account: Account) throws -> GoogleDriveGrant {
    guard
      used.withLock({ used in
        defer { used = true }
        return !used
      }), account.profile == profile, try account.googleDriveCopyIdentity() == identity
    else { throw CloudIdentity.unverified }
    try grant.check()
    return grant
  }
}

extension GoogleDriveCopyAccess {
  package static func authorize(
    _ client: GoogleDriveClient, for selected: Account,
    open: @MainActor @Sendable (URL) -> Bool,
    current: @MainActor @Sendable () async throws -> Account
  )
    async throws -> GoogleDriveCopyAccess
  {
    let identity = try selected.googleDriveCopyIdentity()
    let answer = try await GoogleDriveBrowser(client).authorize(open: open)
    let account = try await current()
    try Task.checkCancellation()
    guard account.profile == selected.profile,
      try account.googleDriveCopyIdentity() == identity
    else { throw CloudIdentity.unverified }
    return try await exchange(
      answer, client: client, for: account, using: CloudIdentityRequest.fetch)
  }

  static func exchange(
    _ answer: GoogleDriveBrowser.Answer, client: GoogleDriveClient, for account: Account,
    using response: CloudConsent.Response
  ) async throws -> GoogleDriveCopyAccess {
    try Task.checkCancellation()
    let expected = try account.googleDriveCopyIdentity()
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
        grant: grant, application: client.id, profile: account.profile, identity: actual)
    } catch {
      try Task.checkCancellation()
      throw CloudIdentity.unverified
    }
  }
}
