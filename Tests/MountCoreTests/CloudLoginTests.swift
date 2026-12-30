import Foundation
import Testing

@testable import MountCore

private func newAccount(_ provider: Provider) -> Account {
  var p = Profile()
  p.kind = provider
  p.name = "Test"
  return Account(p)
}

private let sampleUser = CloudIdentity(
  provider: .drive, subject: "1", address: "one@example.invalid", drive: nil)
private let otherUser = CloudIdentity(
  provider: .drive, subject: "2", address: "one@example.invalid", drive: nil)

private final class Trial: Sendable {
  let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let original = newAccount(.drive)
  var root: URL { home.appending(path: "Cloud.noindex") }
  var binary: URL { home.appending(path: "test-rclone") }
  var waiting: URL { home.appending(path: "waiting") }
  var installed: URL {
    get throws {
      URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
    }
  }
  func stage(_ identity: CloudIdentity = sampleUser, for draft: Account? = nil) throws
    -> CloudApproval
  {
    try CloudApproval(
      draft ?? original, identity: identity, configuration: CloudConfiguration(base: root))
  }
  func entries() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: root.path)
  }

  /// Delegate actual encryption to the installed binary. Only the consent
  /// step and cloud responses are synthetic. Never launch a real browser.
  func simulate(_ outcome: String = "ok") throws {
    let manager = FileManager.default
    try manager.createDirectory(
      at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try manager.createSymbolicLink(at: home.appending(path: "real"), withDestinationURL: installed)
    let script = #"""
      #!/bin/sh
      set -eu
      cd "$(dirname "$0")"
      test "$1" = "--config"
      conf=$2
      test "$3" = "--password-command"
      test "$4" = "/bin/cat"
      test "$5" = "--ask-password=false"
      test "$conf" = "$HOME/account.conf"
      test "$HOME" != "$PWD"
      shift 5
      if [ "$1" = config ] && [ "$2" = encryption ]; then
        exec ./real --config "$conf" --password-command /bin/cat --ask-password=false "$@"
      fi
      if [ "$1" = config ] && [ "$2" = create ]; then
        test "$*" = "config create \#(original.profile.loginRemote) drive scope drive.readonly config_shared_client_id true config_change_team_drive false config_is_local true --no-output"
        case "\#(outcome)" in
          wait) printf '%s' "$$" >waiting; exec /bin/sleep 20;;
          after)
            ./real --config "$conf" --password-command /bin/cat --ask-password=false config create "$3" local --no-output
            printf '%s' "$$" >waiting
            exec /bin/sleep 20;;
          failed) echo 'fixture-private-response' >&2; exit 1;;
        esac
        exec ./real --config "$conf" --password-command /bin/cat --ask-password=false config create "$3" local --no-output
      fi
      if [ "$*" = 'config dump' ]; then
        printf '%s' '{"\#(original.profile.loginRemote)":{"type":"drive","scope":"drive.readonly","token":"{\"token_type\":\"Bearer\",\"access_token\":\"example-data-only\"}"}}'
        exit 0
      fi
      case "$*" in
        "listremotes --json")
          ./real --config "$conf" --password-command /bin/cat --ask-password=false config encryption check >/dev/null
          printf '%s' '[{"name":"\#(original.profile.loginRemote)","type":"drive"}]';;
        *"listremotes --json --exact --name \#(original.profile.loginRemote)")
          printf '%s' '[{"name":"\#(original.profile.loginRemote)","type":"drive"}]';;
        *"lsjson --no-mimetype \#(original.profile.loginRemote):")
          printf '%s' '[{"Name":"Test.txt","IsDir":false,"Size":4}]';;
        *"cat --offset 1 --count 3 --buffer-size 128K \#(original.profile.loginRemote):Test.txt")
          printf 'est';;
        *) exit 1;;
      esac
      """#
    try Data(script.utf8).write(to: binary, options: .atomic)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
  }

  func login(for draft: Account? = nil) async throws -> CloudApproval {
    try await CloudApproval.request(for: draft ?? original, binary: binary, base: root) { _ in
      Data(#"{"user":{"permissionId":"1","emailAddress":"one@example.invalid"}}"#.utf8)
    }
  }
  deinit { try? FileManager.default.removeItem(at: home) }
}

@Test func cloudLoginIsBoundToOneDraftProviderAndIdentity() throws {
  let fixture = Trial()
  defer { withExtendedLifetime(fixture) {} }
  let original = fixture.original
  let link = try fixture.stage()
  for change in ["id", "revision", "kind", "folder", "manual"] {
    var other = original
    switch change {
    case "id": other.profile.id = UUID()
    case "revision": other.profile.catalogRevision = UUID()
    case "kind": other.profile.kind = .onedrive
    case "folder": other.profile.root = "new"
    default: other.profile.host = "some remote"
    }
    #expect(throws: Failure.self) { _ = try link.confirming(other) }
  }
  let approved = try link.confirming(original)
  try approved.profile.validate()
  #expect(approved.cloudAddress == sampleUser.address)
  #expect(original.cloudAddress == nil && original.profile.host.isEmpty)
  #expect(approved.profile.readOnly && !approved.profile.canWrite)
  #expect(throws: Failure.self) { _ = try fixture.stage(otherUser, for: approved) }
  #expect(throws: Failure.self) { try approved.checkCloudReplacement(of: original) }
  #expect(throws: Failure.self) { try original.checkCloudReplacement(of: approved) }
  let wrong = try fixture.stage(otherUser).confirming(original)
  #expect(throws: Failure.self) { try wrong.checkCloudReplacement(of: approved) }
  let scoped = try approved.scoped(to: "folder")
  #expect(scoped.requiredCloudAddress == sampleUser.address)
  #expect(scoped.cloudAccess == nil && scoped.profile.host.isEmpty)
  #expect(throws: Failure.self) { _ = try scoped.checkedConfiguration() }
  #expect(throws: Failure.self) { _ = try fixture.stage(otherUser, for: scoped) }
  let child = try fixture.stage(sampleUser, for: scoped).confirming(scoped)
  #expect(child.profile.root == "folder")
  #expect(child.profile.id != approved.profile.id)
  #expect(child.profile.host != approved.profile.host)
  #expect(try child.checkedConfiguration()?.file != approved.checkedConfiguration()?.file)
}

@Test func cloudLoginRejectsMissingPrivateStateAndNeverFallsBackToManual() throws {
  let fixture = Trial()
  defer { withExtendedLifetime(fixture) {} }
  let approved = try fixture.stage().confirming(fixture.original)
  let unused = URL(filePath: "/usr/bin/false")
  #expect(throws: Failure.self) { _ = try Rclone(profile: approved.profile, binary: unused) }
  for change in ["secret", "id", "type", "credential", "host", "marker", "write"] {
    var broken = approved
    switch change {
    case "secret": broken.secret = "unrelated"
    case "id": broken.profile.id = UUID()
    case "type": broken.profile.kind = .dropbox
    case "credential": broken.cloudAccess = nil
    case "host": broken.profile.host = "manual"
    case "marker": broken.profile.browserLogin = nil
    default: broken.profile.readOnly = false
    }
    #expect(throws: Failure.self) { _ = try Rclone(account: broken, binary: unused) }
    #expect(throws: Failure.self) {
      try broken.saveCredentials { _, _ in Issue.record("bad write") }
    }
  }
  for kind in Provider.allCases where !kind.supportsBrowserLogin {
    let profile = newAccount(kind)
    #expect(!profile.maySignIn)
    #expect(throws: Failure.self) { _ = try CloudApproval.parameters(profile.profile) }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudLoginStopsAtTheRealConsentPromptWithoutOpeningABrowser() throws {
  let fixture = Trial()
  defer { withExtendedLifetime(fixture) {} }
  struct Prompt: Decodable {
    struct Option: Decodable {
      let name: String
      enum CodingKeys: String, CodingKey { case name = "Name" }
    }
    let question: Option
    enum CodingKeys: String, CodingKey { case question = "Option" }
  }
  for provider in [Provider.drive, .onedrive] {
    let profile = newAccount(provider).profile
    let config = try CloudConfiguration(base: fixture.root)
    let real = try fixture.installed
    try config.initialize(with: real)
    let parameters = try CloudApproval.parameters(profile)
    #expect(parameters.suffix(3) == ["config_is_local", "true", "--no-output"])
    // Use the remote/manual prompt to prove scope parsing. Never submit a
    // code, visit any URL, display the prompt text, or start a web server.
    let question = try config.run(
      real, Array(parameters.dropLast(3)) + ["config_is_local", "false", "--non-interactive"],
      limit: 1 << 16)
    #expect(try JSONDecoder().decode(Prompt.self, from: question).question.name == "config_token")
    let result = try config.run(real, ["config", "dump"], limit: 1 << 16)
    let records = try JSONDecoder().decode([String: [String: String]].self, from: result)
    let values = try #require(records[profile.loginRemote])
    #expect(values["token"] == nil)
    #expect(values["type"] == provider.rcloneType)
    if provider == .drive {
      #expect(values["scope"] == "drive.readonly")
    } else {
      #expect(values["access_scopes"] == "Files.Read User.Read offline_access")
    }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudLoginCommitsOnlyAfterExplicitConfirmationAndSuccessfulSave() async throws {
  let fixture = Trial()
  defer { withExtendedLifetime(fixture) {} }
  try fixture.simulate()
  let link = try await fixture.login()
  #expect(link.address == sampleUser.address)
  var approved = try link.confirming(fixture.original)
  approved.profile.catalogRevision = UUID()
  let remote = try Rclone(account: approved, binary: fixture.binary)
  try remote.verify()
  #expect(try remote.list("").map(\.name) == ["Test.txt"])
  #expect(try remote.read("Test.txt", at: 1, count: 3) == Data("est".utf8))
  let privateFile = try #require(try approved.checkedConfiguration()?.file)
  let sealed = try Data(contentsOf: privateFile)
  #expect(sealed.range(of: Data("example-data-only".utf8)) == nil)
  let snapshot = try ConnectionTemplate(approved.profile).encoded()
  let settings = try JSONEncoder().encode(
    SettingsArchive.Connection(approved.profile, favorites: [], includeNetworks: false))
  let summary = try JSONEncoder().encode(approved.profile)
  for data in [snapshot, settings, summary] {
    #expect(data.range(of: Data(sampleUser.address.utf8)) == nil)
    #expect(data.range(of: Data("cloudAccess".utf8)) == nil)
    #expect(data.range(of: Data("example-data-only".utf8)) == nil)
  }
  #expect(try ConnectionTemplate.read(snapshot).profile.host.isEmpty)
  var stored = Data()
  try approved.saveCredentials { data, id in
    #expect(id == approved.profile.id)
    stored = data
  }
  #expect(!stored.isEmpty)
  #expect(stored.range(of: Data("example-data-only".utf8)) == nil)
  let reopened = try JSONDecoder().decode(Account.self, from: stored)
  #expect(reopened.cloudAddress == sampleUser.address)
  try approved.checkCloudReplacement(of: reopened)
  approved.retireCloudAccess(unlessKeptBy: reopened)
  #expect(try Data(contentsOf: privateFile) == sealed)
  do {
    let retry = try await fixture.login(for: approved)
    let new = try retry.confirming(approved)
    try new.checkCloudReplacement(of: approved)
    #expect(throws: Failure.self) { try new.saveCredentials { _, _ in throw Failure("denied") } }
    #expect(try Data(contentsOf: privateFile) == sealed)
    try remote.verify()
  }
  #expect(try fixture.entries().count == 1)
  let final = try await fixture.login(for: approved).confirming(approved)
  let finalFile = try #require(try final.checkedConfiguration()?.file)
  try final.saveCredentials { _, _ in }
  approved.retireCloudAccess(unlessKeptBy: final)
  #expect(!FileManager.default.fileExists(atPath: privateFile.path))
  #expect(FileManager.default.fileExists(atPath: finalFile.path))
  final.retireCloudAccess()
  #expect(try fixture.entries().isEmpty)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func cloudLoginFailureAndCancellationLeaveNoPendingCredential() async throws {
  for outcome in ["failed", "wait", "network", "after"] {
    let fixture = Trial()
    defer { withExtendedLifetime(fixture) {} }
    try fixture.simulate(outcome)
    let task = Task {
      try await CloudApproval.request(
        for: fixture.original, binary: fixture.binary, base: fixture.root
      ) { _ in
        throw Failure("fixture-private-response")
      }
    }
    defer { task.cancel() }
    if outcome == "wait" || outcome == "after" {
      for _ in 0..<300 {
        if FileManager.default.fileExists(atPath: fixture.waiting.path) { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      #expect(FileManager.default.fileExists(atPath: fixture.waiting.path))
      task.cancel()
      await #expect(throws: CancellationError.self) { _ = try await task.value }
    } else {
      do {
        _ = try await task.value
        Issue.record("Unexpected success")
      } catch {
        #expect(!error.localizedDescription.contains("fixture-private-response"))
      }
    }
    #expect(try fixture.entries().isEmpty)
    #expect(fixture.original.cloudAddress == nil)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
@MainActor
func cloudLoginCanRetireAfterARefreshWithoutHoldingTheMainActor() async throws {
  let fixture = Trial()
  defer { withExtendedLifetime(fixture) {} }
  try fixture.simulate()
  let account = try await fixture.login().confirming(fixture.original)
  try account.saveCredentials { _, _ in }
  let file = try #require(try account.checkedConfiguration()?.file)
  let bytes = try Data(contentsOf: file)
  try bytes.write(to: file, options: .atomic)
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  @Sendable func unexpected() throws -> URL {
    Issue.record("The replacement still uses that login")
    throw CloudConfiguration.invalid
  }
  #expect(account.retireCloudAccess(unlessKeptBy: account, locating: unexpected) == nil)
  var unrelated = account
  unrelated.profile.id = UUID()
  #expect(unrelated.retireCloudAccess(locating: unexpected) == nil)
  #expect(try Data(contentsOf: file) == bytes)

  let replacement = try await fixture.login(for: account).confirming(account)
  try replacement.checkCloudReplacement(of: account)
  try replacement.saveCredentials { _, _ in }
  let next = try #require(try replacement.checkedConfiguration()?.file)
  let saved = try Data(contentsOf: next)
  let gate = DispatchSemaphore(value: 0)
  defer { gate.signal() }
  let start = ContinuousClock.now
  let task = account.retireCloudAccess(unlessKeptBy: replacement) {
    guard !Thread.isMainThread else { throw CloudConfiguration.invalid }
    try Data().write(to: fixture.waiting)
    guard gate.wait(timeout: .now() + 5) == .success else { throw CloudConfiguration.invalid }
    return fixture.binary
  }
  let elapsed = start.duration(to: .now)
  let job = try #require(task)
  for _ in 0..<250 {
    if FileManager.default.fileExists(atPath: fixture.waiting.path) { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  try #require(FileManager.default.fileExists(atPath: fixture.waiting.path))
  await Task.yield()
  #expect(try Data(contentsOf: file) == bytes)
  #expect(try Data(contentsOf: next) == saved)
  print("PASS cloud retirement returned to the main actor in \(elapsed) with rclone held")
  gate.signal()
  await job.value
  #expect(!FileManager.default.fileExists(atPath: file.path))
  #expect(try Data(contentsOf: next) == saved)
  replacement.retireCloudAccess()
  #expect(try fixture.entries().isEmpty)
}
