import Foundation

/// Only refresh credentials enter the existing per-account Keychain record.
/// The short-lived lease is shared across concurrent reads of that account.
struct DropboxAccess: Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
  private enum CodingKeys: String, CodingKey { case owner, identity, refresh }
  let owner: UUID
  let identity: CloudIdentity
  private let refresh: String
  let cache = DropboxLeases()
  private(set) var api = DropboxAPI.service
  var description: String { "DropboxAccess" }
  var debugDescription: String { description }

  init(owner: UUID, identity: CloudIdentity, refresh: String, api: DropboxAPI) {
    self.owner = owner
    self.identity = identity
    self.refresh = refresh
    self.api = api
  }

  static func validRefresh(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 8192 && value.utf8.allSatisfy { (33...126).contains($0) }
  }

  func validate() throws {
    try identity.validate()
    guard identity.provider == .dropbox, Self.validRefresh(refresh) else {
      throw CloudIdentity.unverified
    }
  }

  private func renew(_ http: DropboxHTTP) throws -> DropboxLease {
    guard let key = identity.appKey else { throw CloudIdentity.unverified }
    let data = try http.grant([
      ("grant_type", "refresh_token"), ("client_id", key), ("refresh_token", refresh),
      ("scope", DropboxLogin.scopes),
    ])
    let grant = try DropboxGrant(data, initial: false)
    // Dropbox's refresh credential is long-lived. Never adopt a new one
    // without a new consent and Keychain save.
    guard grant.refresh == nil || grant.refresh?.utf8.elementsEqual(refresh.utf8) == true else {
      throw DropboxHTTP.needsLogin
    }
    let current = try grant.identify(http, appKey: key, subject: identity.subject)
    guard identity.sameAccount(as: current) else { throw CloudApproval.wrongAccount }
    return grant.lease
  }

  /// One retry for a rejected bearer before receiving any file bytes. No
  /// polling, preemptive timers or retries for throttling and transport errors.
  func authorized<T>(_ http: DropboxHTTP, perform: (String) throws -> T) throws -> T {
    for attempt in 0...1 {
      let lease = try cache.acquire(http) { try renew(http) }
      try http.check()
      do {
        return try perform(lease.bearer)
      } catch let issue as Failure where issue.status == 401 {
        cache.reject(lease, terminal: attempt == 1)
      }
    }
    throw DropboxHTTP.needsLogin
  }

  func revoke() async throws {
    try await CloudCopyTransfers.dropboxConsent.run(for: owner) { control in
      let connection = try DropboxHTTP(api, control: control)
      let lease = try cache.acquire(connection) { try renew(connection) }
      // A lost response can mean revocation already succeeded. Do not retry.
      let receipt = try connection.get(.revoke, bearer: lease.bearer)
      guard
        receipt.isEmpty
          || (try? JSONSerialization.jsonObject(with: receipt, options: .fragmentsAllowed))
            is NSNull
      else { throw DropboxHTTP.invalid }
      cache.revoke()
    }
  }
}

/// One on-demand refresh for all waiters. The condition is never held
/// across a network request or while streaming to Finder.
final class DropboxLeases: @unchecked Sendable {
  private let condition = NSCondition()
  private var current: DropboxLease?
  private var renewing = false
  private var revoked = false
  private var failure: (until: ContinuousClock.Instant, issue: Failure)?

  func seed(_ lease: DropboxLease) {
    condition.withLock { if !revoked { current = lease } }
  }

  func reject(_ lease: DropboxLease, terminal: Bool) {
    condition.withLock {
      guard current?.id == lease.id else { return }
      current = nil
      if terminal { revoked = true }
      condition.broadcast()
    }
  }

  func revoke() {
    condition.withLock {
      revoked = true
      current = nil
      condition.broadcast()
    }
  }

  func acquire(_ request: DropboxHTTP, refresh: () throws -> DropboxLease) throws -> DropboxLease {
    try request.check()
    condition.lock()
    while renewing && !revoked {
      _ = condition.wait(until: Date(timeIntervalSinceNow: 0.2))
      do { try request.check() } catch {
        condition.unlock()
        throw error
      }
    }
    if revoked {
      condition.unlock()
      throw DropboxHTTP.needsLogin
    }
    if let current, current.expires > .now {
      condition.unlock()
      return current
    }
    if let failure, failure.until > .now {
      condition.unlock()
      throw failure.issue
    }
    renewing = true
    current = nil
    failure = nil
    condition.unlock()
    let result = Result { try refresh() }
    condition.lock()
    defer {
      renewing = false
      condition.broadcast()
      condition.unlock()
    }
    guard !revoked else { throw DropboxHTTP.needsLogin }
    switch result {
    case .success(let lease):
      current = lease
      return lease
    case .failure(let error):
      if let issue = error as? Failure {
        if issue.status == 401 {
          revoked = true
        } else if issue.status != 499 {
          failure = (.now.advanced(by: .seconds(2)), issue)
        }
      }
      throw error
    }
  }
}
