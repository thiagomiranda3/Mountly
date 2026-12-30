import Foundation
import Testing

@testable import MountCore

private enum LibrarySample {
  static let identifier = "b!Sample_Only_librAry-30495"
  static let path = "https://exemplo.sharepoint.com/sites/Equipe/Shared%20Documents"
  static var draft: Account {
    var p = Profile()
    p.kind = .onedrive
    p.name = "Test"
    return Account(p)
  }

  static func configuration(_ override: [String: String] = [:], remote: String = "New") throws
    -> Data
  {
    let entry = [
      "type": "onedrive", "access_scopes": "Files.Read.All User.Read offline_access",
      "drive_id": identifier, "drive_type": "documentLibrary",
      "token": #"{"access_token":"test-only","token_type":"Bearer"}"#,
    ]
    return try JSONEncoder().encode([remote: entry.merging(override) { _, new in new }])
  }

  static func consent(_ override: [String: String] = [:]) throws -> CloudConsent {
    let library = try #require(SharePointID(identifier))
    return try CloudConsent(
      configuration(override), remote: "New", provider: .onedrive, library: library)
  }

  static func response(_ request: URLRequest, drive: [String: String] = [:]) throws -> Data {
    let url = try #require(request.url)
    #expect(url.host == "graph.microsoft.com" && url.scheme == "https")
    #expect(request.httpMethod == "GET" && request.httpBody == nil)
    #expect(!request.httpShouldHandleCookies)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only")
    if url.path == "/v1.0/me" {
      return Data(#"{"id":"example","userPrincipalName":"test@example.invalid"}"#.utf8)
    }
    #expect(url.path == "/v1.0/drives/" + identifier)
    #expect(url.query == "$select=id,driveType,name,webUrl")
    let saved = [
      "id": identifier, "name": "Projetos", "driveType": "documentLibrary", "webUrl": path,
    ]
    return try JSONEncoder().encode(saved.merging(drive) { _, new in new })
  }
}

@Test func sharePointConfirmsTheRequestedLibraryAndKeepsTheIdentityPrivate() async throws {
  let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: home) }
  let base = home.appending(path: "Private.noindex")
  let account = LibrarySample.draft
  let id = try #require(SharePointID(LibrarySample.identifier))
  #expect(!String(reflecting: id).contains(id.value))
  let parameters = try CloudApproval.parameters(account.profile, library: id)
  #expect(parameters.contains("Files.Read.All User.Read offline_access"))
  #expect(parameters.contains("driveid"))
  #expect(!parameters.joined().contains(id.value))
  #expect(!parameters.joined().contains("Write") && !parameters.joined().contains("Sites."))
  let identity = try await LibrarySample.consent().identify { try LibrarySample.response($0) }
  #expect(identity.drive == id.value && identity.homeKind == nil)
  #expect(identity.library?.location == "exemplo.sharepoint.com/sites/Equipe/Shared Documents")
  let approval = try CloudApproval(
    account, identity: identity, configuration: CloudConfiguration(base: base))
  #expect(approval.address == "test@example.invalid")
  #expect(approval.destination?.contains("Projetos") == true)
  let signedIn = try approval.confirming(account)
  #expect(signedIn.usesSharePoint && signedIn.cloudDestination == approval.destination)
  #expect(signedIn.profile.readOnly && !signedIn.profile.canWrite)
  #expect(try signedIn.loginLibrary(nil) == id)
  let serialized = try JSONEncoder().encode(signedIn.profile)
  for value in [id.value, "exemplo", "Projetos", "test@example.invalid", "test-only"] {
    #expect(!serialized.contains(Data(value.utf8)))
  }

  var sibling = signedIn
  sibling.detachCloudSubfolder()
  #expect(sibling.cloudAddress == nil && sibling.requiredCloudAddress == approval.address)
  #expect(sibling.usesSharePoint && sibling.cloudDestination == approval.destination)
  #expect(try sibling.loginLibrary(nil) == id)
  let other = try #require(SharePointID(id.value + "b"))
  for draft in [signedIn, sibling] {
    #expect(throws: Failure.self) { _ = try draft.loginLibrary(other) }
    for (subject, drive, library) in [
      ("example", id.value, nil), ("Example", id.value, identity.library),
      ("example", other.value, identity.library),
    ] {
      let change = CloudIdentity(
        provider: .onedrive, subject: subject, address: identity.address, drive: drive,
        library: library)
      #expect(throws: Failure.self) {
        _ = try CloudApproval(
          draft, identity: change, configuration: CloudConfiguration(base: base))
      }
    }
  }
  var write = signedIn
  write.profile.readOnly = false
  #expect(throws: Failure.self) { _ = try write.checkedConfiguration() }
  let renamed = try await LibrarySample.consent().identify {
    try LibrarySample.response($0, drive: ["name": "Outros"])
  }
  #expect(identity.sameAccount(as: renamed))
  let updated = try CloudApproval(
    signedIn, identity: renamed, configuration: CloudConfiguration(base: base)
  ).confirming(signedIn)
  try updated.checkCloudReplacement(of: signedIn)
  #expect(updated.cloudDestination?.contains("Outros") == true)
}

@Test func sharePointRejectsWrongConfigurationAndUntrustedDisplayValues() async throws {
  let id = LibrarySample.identifier
  for value in [
    "", "token", "b!short", "https://exemplo.sharepoint.com/", id + "/items", id + "?x",
    id + "#other", id + "%2f", id + "\0", id + "\u{202E}x", id + String(repeating: "x", count: 600),
  ] {
    #expect(SharePointID(value) == nil)
  }
  #expect(SharePointID(" " + id + "\n")?.value == id)
  for fields in [
    ["drive_id": id.lowercased()], ["drive_type": "business"], ["drive_type": "personal"],
    ["access_scopes": Provider.oneDriveLoginScopes],
    ["access_scopes": "Files.ReadWrite.All User.Read offline_access"],
    ["root_folder_id": "other"], ["region": "other"], ["disable_site_permission": "true"],
  ] {
    #expect(throws: Failure.self) { _ = try LibrarySample.consent(fields) }
  }
  #expect(throws: Failure.self) {
    _ = try CloudConsent(LibrarySample.configuration(), remote: "New", provider: .onedrive)
  }
  let consent = try LibrarySample.consent()
  var bad = [
    ["id": id.uppercased()], ["driveType": "personal"], ["driveType": "business"], ["name": ""],
    ["name": "Projects\nFolder"], ["name": "\u{202e}hey"],
    ["name": String(repeating: "x", count: 513)],
  ]
  for value in [
    "http://x.sharepoint.com/sites/A", "https://x.sharepoint.com.evil.invalid/path",
    "https://me@x.sharepoint.com/path", "https://x.sharepoint.com:44/path",
    "https://x.sharepoint.com/a%2fb", "https://x.sharepoint.com/sites/%2e%2e",
    "https://x.sharepoint.com/%0a", "https://x.sharepoint.com/a?key=fake",
    "https://x.sharepoint.com/a#x", "https://x.sharepoint.com/",
    "https://x.sharepoint.com/a%E2%80%AEb",
  ] {
    bad.append(["webUrl": value])
  }
  for fields in bad {
    await #expect(throws: Failure.self) {
      _ = try await consent.identify { try LibrarySample.response($0, drive: fields) }
    }
  }
  for step in ["/v1.0/me", "/v1.0/drives/" + id] {
    do {
      _ = try await consent.identify { req in
        if req.url?.path == step { throw CloudIdentityRequest.Denied() }
        return try LibrarySample.response(req)
      }
      Issue.record("Accepted denied access")
    } catch let issue as Failure {
      #expect(issue.status == 403 && issue.message == SharePointID.denied.message)
      #expect(!issue.message.contains(id))
    }
  }
  let cancelled = Task {
    try await consent.identify { req in
      if req.url?.path == "/v1.0/me" {
        withUnsafeCurrentTask { $0?.cancel() }
      } else {
        Issue.record("Called Graph after cancellation")
      }
      return try LibrarySample.response(req)
    }
  }
  await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
}

@Test func sharePointKeepsLegacyOneDriveAndPersonalLoginScopes() async throws {
  let legacy = Data(
    #"{"provider":"OneDrive","subject":"example","address":"test@example.invalid","drive":"legacy"}"#
      .utf8)
  let old = try JSONDecoder().decode(CloudIdentity.self, from: legacy)
  try old.validate()
  #expect(old.library == nil && old.homeKind == nil && old.destination != nil)
  for kind in ["personal", "business"] {
    let record = try LibrarySample.configuration([
      "drive_type": kind, "drive_id": "legacy", "access_scopes": Provider.oneDriveLoginScopes,
    ])
    let consent = try CloudConsent(record, remote: "New", provider: .onedrive)
    let identity = try await consent.identify { request in
      if request.url?.path == "/v1.0/me" { return try LibrarySample.response(request) }
      #expect(request.url?.path == "/v1.0/me/drive")
      return try JSONEncoder().encode(["id": "legacy", "driveType": kind])
    }
    #expect(old.sameAccount(as: identity))
    #expect(identity.homeKind?.rawValue == kind && identity.library == nil)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func sharePointRealRcloneStopsAtConsentAndUsesOnlyTheGivenDrive() throws {
  let helper = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: home) }
  let base = home.appending(path: "Private.noindex")
  let profile = LibrarySample.draft.profile
  let id = try #require(SharePointID(LibrarySample.identifier))
  let configuration = try CloudConfiguration(base: base)
  try configuration.initialize(with: helper)
  let parameters = try CloudApproval.parameters(profile, library: id)
  let question = try configuration.run(
    helper, Array(parameters.dropLast(3)) + ["config_is_local", "false", "--non-interactive"],
    limit: 1 << 16, loginLibrary: id)
  struct Prompt: Decodable {
    struct OptionInfo: Decodable {
      let name: String
      let initialValue: String?
      enum CodingKeys: String, CodingKey {
        case name = "Name"
        case initialValue = "Default"
      }
    }
    let option: OptionInfo
    enum CodingKeys: String, CodingKey { case option = "Option" }
  }
  let decoder = JSONDecoder()
  #expect(try decoder.decode(Prompt.self, from: question).option.name == "config_token")
  let settings = try configuration.run(helper, ["config", "dump"], limit: 1 << 16)
  let records = try decoder.decode([String: [String: String]].self, from: settings)
  let entry = try #require(records[profile.loginRemote])
  #expect(entry["access_scopes"] == Provider.libraryLoginScopes)
  #expect(entry["token"] == nil && entry["drive_id"] == nil)

  let lookup = try CloudConfiguration(base: base)
  try lookup.initialize(with: helper)
  let args = CloudApproval.siteParameters(profile)
  let prompt = try lookup.run(
    helper, Array(args.dropLast(3)) + ["config_is_local", "false", "--non-interactive"],
    limit: 1 << 16)
  #expect(try decoder.decode(Prompt.self, from: prompt).option.name == "config_token")
  let data = try lookup.run(helper, ["config", "dump"], limit: 1 << 16)
  let lookupRecords = try decoder.decode([String: [String: String]].self, from: data)
  let temp = try #require(lookupRecords[profile.loginRemote])
  #expect(temp["access_scopes"] == Provider.siteLookupScopes)
  #expect(temp["token"] == nil && temp["drive_id"] == nil)

  // Exercise only rclone's two local, pre-Graph questions. Use a synthetic
  // response in an unrelated temporary config, no browser or authorization.
  let mock = home.appending(path: "mock.conf")
  let text = """
    [mock]
    type = onedrive
    access_scopes = Files.Read.All User.Read offline_access
    token = {"access_token":"example-only","token_type":"Bearer","expiry":"2099-01-01T00:00:00Z"}
    """
  try Data(text.utf8).write(to: mock, options: .withoutOverwriting)
  let environment = [
    "HOME": home.path, "RCLONE_ONEDRIVE_DRIVE_ID": id.value,
    "HTTPS_PROXY": "http://127.0.0.1:1", "HTTP_PROXY": "http://127.0.0.1:1",
  ]
  for (state, value, name) in [
    ("driveid", "", "config_driveid_fixed"), ("driveid_end", id.value, "config_driveid"),
  ] {
    let reply = try Helper.run(
      helper,
      [
        "--config", mock.path, "config", "update", "mock", "--continue", "--state", state,
        "--result", value,
      ], env: environment, limit: 1 << 16, timeout: 4)
    let option = try decoder.decode(Prompt.self, from: reply).option
    #expect(option.name == name && option.initialValue == id.value)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func sharePointScopedProcessClearsTheOverrideAndPreservesTheAccountOnFailure() async throws {
  let real = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let manager = FileManager.default
  try manager.createDirectory(
    at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? manager.removeItem(at: home) }
  let base = home.appending(path: "Private.noindex")
  let draft = LibrarySample.draft
  let id = try #require(SharePointID(LibrarySample.identifier))
  let helper = home.appending(path: "login")
  try manager.createSymbolicLink(at: home.appending(path: "real"), withDestinationURL: real)
  let config = try LibrarySample.configuration(remote: draft.profile.loginRemote)
  try config.write(to: home.appending(path: "response"))
  let script = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    test "$1" = "--config" && test "$2" = "$HOME/account.conf"
    conf="$2"
    shift 5
    if [ "$1" = config ] && [ "$2" = create ]; then
      test "$*" = "config create \#(draft.profile.loginRemote) onedrive access_scopes Files.Read.All User.Read offline_access config_type driveid config_is_local true --no-output"
      test "$RCLONE_ONEDRIVE_DRIVE_ID" = "\#(id.value)"
      if [ -e refused ]; then echo "provider-diagnostic-private" >&2; exit 1; fi
      exec ./real --config "$conf" --password-command /bin/cat --ask-password=false config create "$3" local --no-output
    fi
    test -z "${RCLONE_ONEDRIVE_DRIVE_ID:-}"
    if [ "$*" = 'config dump' ]; then exec /bin/cat response; fi
    if [ "$1" = config ] && [ "$2" = encryption ]; then
      exec ./real --config "$conf" --password-command /bin/cat --ask-password=false "$@"
    fi
    exit 1
    """#
  try Data((script + "\n").utf8).write(to: helper)
  try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
  let approval = try await CloudApproval.request(
    for: draft, binary: helper, base: base, library: id
  ) {
    try LibrarySample.response($0)
  }
  let account = try approval.confirming(draft)
  let original = try #require(try account.checkedConfiguration())
  try original.validate()
  let bytes = try Data(contentsOf: original.file)
  #expect(!bytes.contains(Data(id.value.utf8)))
  try Data().write(to: home.appending(path: "refused"))
  do {
    _ = try await CloudApproval.request(for: account, binary: helper, base: base) { _ in
      Issue.record("Graph called before authorization")
      return Data()
    }
    Issue.record("Renewal was not refused")
  } catch let problem as Failure {
    #expect(problem.message == SharePointID.unavailable.message)
    #expect(!problem.message.contains("provider-diagnostic-private"))
  }
  try original.validate()
  #expect(try Data(contentsOf: original.file) == bytes)
  #expect(try manager.contentsOfDirectory(atPath: base.path).count == 1)
}
