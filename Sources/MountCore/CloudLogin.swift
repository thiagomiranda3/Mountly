import Foundation

/// The opaque Keychain record holds the key, not a bearer token. Neither it
/// nor the provider's personal identifiers is part of Profile or a template.
struct CloudAccess: Codable, Sendable {
  let owner: UUID
  let identity: CloudIdentity
  let configuration: CloudConfiguration
}

extension Profile {
  var loginRemote: String { "Mountly-" + id.uuidString }

  func validateLoginTarget() throws {
    if browserLogin == true {
      guard kind.supportsBrowserLogin, host == loginRemote, readOnly, !canWrite,
        localEdits != true, autoUpload != true, keepDrafts != true
      else { throw CloudIdentity.unverified }
    } else if kind.cloud && host == loginRemote {
      // Loss of the marker must never turn a private connection into a
      // lookup in an unrelated, ordinary rclone configuration.
      throw CloudIdentity.unverified
    }
  }
}

extension Account {
  private var authenticatedIdentity: CloudIdentity? {
    cloudAccess?.identity ?? dropboxAccess?.identity
  }
  package var cloudAddress: String? { authenticatedIdentity?.address }
  package var dropboxAppKey: String? { loginExpectation?.appKey }
  package func revokeDropbox() async throws {
    _ = try checkedConfiguration()
    guard let dropboxAccess else { throw CloudIdentity.unverified }
    try await dropboxAccess.revoke()
  }
  package var requiredCloudAddress: String? { requiredIdentity?.address }
  package var maySignIn: Bool {
    profile.kind.supportsBrowserLogin
      && (authenticatedIdentity != nil || (profile.catalogRevision == nil && profile.host.isEmpty))
  }
  var loginExpectation: CloudIdentity? { authenticatedIdentity ?? requiredIdentity }

  func checkedConfiguration() throws -> CloudConfiguration? {
    try profile.validateLoginTarget()
    guard requiredIdentity == nil else { throw CloudIdentity.unverified }
    if let dropboxAccess {
      try dropboxAccess.validate()
      guard cloudAccess == nil, profile.kind == .dropbox, profile.browserLogin == true,
        dropboxAccess.owner == profile.id, secret.isEmpty, token.isEmpty
      else { throw CloudIdentity.unverified }
      return nil
    }
    guard let cloudAccess else {
      guard profile.browserLogin != true else { throw CloudIdentity.unverified }
      return nil
    }
    try cloudAccess.identity.validate()
    guard profile.kind.supportsRcloneLogin, profile.browserLogin == true,
      cloudAccess.owner == profile.id,
      cloudAccess.identity.provider == profile.kind, secret.isEmpty, token.isEmpty
    else { throw CloudIdentity.unverified }
    return cloudAccess.configuration
  }

  package func checkCloudReplacement(of old: Account?) throws {
    _ = try checkedConfiguration()
    guard let old else { return }
    _ = try old.checkedConfiguration()
    guard let before = old.authenticatedIdentity else {
      guard authenticatedIdentity == nil else { throw CloudIdentity.unverified }
      return
    }
    guard let after = authenticatedIdentity, old.profile.id == profile.id,
      before.sameAccount(as: after)
    else { throw CloudIdentity.unverified }
  }

  /// Call only after a confirmed Keychain removal or replacement.
  package func retireCloudAccess(unlessKeptBy replacement: Account? = nil) {
    retireCloudAccess(unlessKeptBy: replacement) { try Helper.installed("rclone") }
  }

  @discardableResult
  func retireCloudAccess(
    unlessKeptBy replacement: Account? = nil,
    locating binary: @escaping @Sendable () throws -> URL
  ) -> Task<Void, Never>? {
    guard let cloudAccess, cloudAccess.owner == profile.id, profile.browserLogin == true,
      cloudAccess.identity.provider == profile.kind, profile.kind.supportsRcloneLogin,
      let type = profile.kind.rcloneType, profile.host.utf8.elementsEqual(profile.loginRemote.utf8)
    else { return nil }
    if let next = replacement?.cloudAccess, next.configuration.matches(cloudAccess.configuration) {
      return nil
    }
    return cloudAccess.configuration.retire(
      remote: profile.loginRemote, type: type, locating: binary)
  }

  mutating func detachCloudSubfolder() {
    guard let authenticatedIdentity else { return }
    // A second connection must own its login, otherwise removing one
    // profile would revoke its sibling's credentials.
    requiredIdentity = authenticatedIdentity
    cloudAccess = nil
    dropboxAccess = nil
    profile.host = ""
    profile.browserLogin = nil
  }
}

/// Stage a login, ask the provider who signed in, then bind explicit
/// confirmation to exactly the draft that requested it.
package struct CloudApproval: Sendable {
  private static let worker = DispatchQueue(label: "Mountly.cloud.login", qos: .userInitiated)
  private let draft: Profile
  private enum Access: Sendable {
    case rclone(CloudAccess)
    case dropbox(DropboxAccess)
    var identity: CloudIdentity {
      switch self {
      case .rclone(let account): account.identity
      case .dropbox(let account): account.identity
      }
    }
  }
  private let access: Access
  package var address: String { access.identity.address }
  package var destination: String? { access.identity.destination }

  init(_ original: Account, identity: CloudIdentity, configuration: CloudConfiguration) throws {
    try identity.validate()
    guard original.maySignIn, identity.provider.supportsRcloneLogin,
      identity.provider == original.profile.kind,
      original.loginExpectation?.sameAccount(as: identity) != false
    else { throw Self.wrongAccount }
    draft = original.profile
    access = .rclone(CloudAccess(owner: draft.id, identity: identity, configuration: configuration))
  }

  init(_ original: Account, dropbox: DropboxAccess) throws {
    try dropbox.validate()
    guard original.maySignIn, original.profile.kind == .dropbox,
      original.profile.id == dropbox.owner,
      original.loginExpectation?.sameAccount(as: dropbox.identity) != false
    else { throw Self.wrongAccount }
    draft = original.profile
    access = .dropbox(dropbox)
  }

  static var wrongAccount: Failure {
    Failure(
      L(
        "Essa conta é diferente da conexão original. Entre com a mesma conta ou crie outra conexão."
      ))
  }

  package func confirming(_ original: Account) throws -> Account {
    guard original.profile == draft, original.profile.host.utf8.elementsEqual(draft.host.utf8),
      original.profile.root.utf8.elementsEqual(draft.root.utf8), original.maySignIn,
      original.loginExpectation?.sameAccount(as: access.identity) != false
    else { throw Self.wrongAccount }
    var confirmed = original
    switch access {
    case .rclone(let login): confirmed.cloudAccess = login
    case .dropbox(let login): confirmed.dropboxAccess = login
    }
    confirmed.requiredIdentity = nil
    confirmed.profile.host = draft.loginRemote
    confirmed.profile.browserLogin = true
    confirmed.profile.readOnly = true
    confirmed.secret = ""
    confirmed.token = ""
    _ = try confirmed.checkedConfiguration()
    return confirmed
  }

  package func checking(_ choice: SharePointCatalog.Choice) throws -> Self {
    guard choice.matches(access.identity) else { throw Self.wrongAccount }
    return self
  }

  @concurrent package static func libraries(for account: Account, at site: SharePointSite)
    async throws -> SharePointCatalog
  {
    try await libraries(
      for: account, at: site, binary: Helper.installed("rclone"),
      base: CloudConfiguration.root)
  }

  /// Use the same isolated, encrypted rclone setup as the existing login.
  /// The lookup config goes away before displaying a list or asking for a
  /// library login. No credential or config is returned to the chooser.
  @concurrent static func libraries(
    for account: Account, at site: SharePointSite, binary: URL, base: URL,
    response: CloudConsent.Response = CloudIdentityRequest.fetch
  ) async throws -> SharePointCatalog {
    guard account.profile.kind == .onedrive, account.maySignIn, account.loginExpectation == nil
    else { throw Self.wrongAccount }
    let remote = account.profile.loginRemote
    do {
      let consent = try await RecoveryIO.readCopy(on: worker) {
        let config = try CloudConfiguration(base: base)
        defer { config.discard() }
        try config.initialize(with: binary)
        let args = siteParameters(account.profile)
        _ = try config.run(binary, args, limit: 4096, timeout: 180, cancellable: true)
        let result = try config.run(
          binary, ["config", "dump"], limit: 128 << 10, timeout: 8, cancellable: true)
        return try CloudConsent(result, remote: remote, provider: .onedrive, siteLookup: true)
      }
      try Task.checkCancellation()
      return try await consent.catalog(at: site, with: response)
    } catch {
      try Task.checkCancellation()
      if error is CloudIdentityRequest.Denied { throw SharePointSite.denied }
      throw SharePointSite.unavailable
    }
  }

  static func siteParameters(_ profile: Profile) -> [String] {
    [
      "config", "create", profile.loginRemote, "onedrive", "access_scopes",
      Provider.siteLookupScopes, "config_type", "onedrive", "config_is_local", "true",
      "--no-output",
    ]
  }

  static func parameters(_ profile: Profile, library: SharePointID? = nil) throws -> [String] {
    guard profile.kind.supportsRcloneLogin, let type = profile.kind.rcloneType else {
      throw CloudIdentity.unverified
    }
    let options: [String]
    if library != nil {
      guard profile.kind == .onedrive else { throw CloudIdentity.unverified }
      options = ["access_scopes", Provider.libraryLoginScopes, "config_type", "driveid"]
    } else {
      options = profile.kind.loginParameters
    }
    return ["config", "create", profile.loginRemote, type] + options
      + ["config_is_local", "true", "--no-output"]
  }

  @concurrent package static func request(for account: Account, library: SharePointID? = nil)
    async throws -> Self
  {
    guard account.maySignIn, account.profile.kind.supportsRcloneLogin else {
      throw CloudIdentity.unverified
    }
    let binary = try Helper.installed("rclone")
    return try await request(
      for: account, binary: binary, base: CloudConfiguration.root, library: library)
  }

  @concurrent static func request(
    for account: Account, binary: URL, base: URL, library requested: SharePointID? = nil,
    response: CloudConsent.Response = CloudIdentityRequest.fetch
  ) async throws -> Self {
    guard account.maySignIn, account.profile.kind.supportsRcloneLogin else {
      throw CloudIdentity.unverified
    }
    let library = try account.loginLibrary(requested)
    let profile = account.profile
    let (config, consent) = try await RecoveryIO.readCopy(on: worker) {
      let config = try CloudConfiguration(base: base)
      try config.initialize(with: binary)
      do {
        _ = try config.run(
          binary, try parameters(profile, library: library), limit: 4096, timeout: 180,
          cancellable: true, loginLibrary: library)
      } catch {
        try Task.checkCancellation()
        if library != nil { throw SharePointID.unavailable }
        throw error
      }
      // This is the single-section file just created, never the user's
      // rclone.conf. All diagnostic and parsing failures are redacted.
      let result = try config.run(
        binary, ["config", "dump"], limit: 128 << 10, timeout: 8, cancellable: true)
      return (
        config,
        try CloudConsent(
          result, remote: profile.loginRemote, provider: profile.kind, library: library)
      )
    }
    try Task.checkCancellation()
    let identity = try await consent.identify(with: response)
    try Task.checkCancellation()
    return try Self(account, identity: identity, configuration: config)
  }
}

#if DEBUG
  extension CloudApproval {
    /// A non-mountable draft. It cannot pass the encrypted file check on save.
    package static func preview(
      for draft: Account, base: URL, library: SharePointID? = nil, dropboxPort: UInt16 = 1
    ) throws
      -> Self
    {
      if draft.profile.kind == .dropbox {
        let identity = CloudIdentity(
          provider: .dropbox, subject: "dbid:EXAMPLE_ONLY", address: "teste@example.invalid",
          drive: nil, appKey: "exampleAppKey123")
        return try Self(
          draft,
          dropbox: DropboxAccess(
            owner: draft.profile.id, identity: identity,
            refresh: "preview-only", api: .loopback(dropboxPort)))
      }
      let id = try draft.loginLibrary(library)
      let fake = CloudIdentity(
        provider: draft.profile.kind, subject: "test",
        address: "teste@example.invalid",
        drive: draft.profile.kind == .drive ? nil : id?.value ?? "Test",
        homeKind: draft.profile.kind == .onedrive && id == nil ? .business : nil,
        library: id == nil
          ? nil
          : try SharePointLibrary(
            name: "Projetos",
            webURL: "https://exemplo.sharepoint.com/sites/Equipe/Shared%20Documents"))
      return try Self(draft, identity: fake, configuration: CloudConfiguration(base: base))
    }
  }
#endif
