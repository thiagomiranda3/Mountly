import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  let oneDriveTestClient = "11111111-1234-4567-89ab-100000000001"

  func oneDriveTestAccount(at root: URL) throws -> Account {
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    var profile = Profile()
    profile.kind = .onedrive
    profile.name = "Personal"
    let draft = Account(profile)
    return try CloudApproval.preview(for: draft, base: root.appendingPathComponent("login"))
      .confirming(draft)
  }

  func oneDriveReply(_ auth: OneDriveCopyLogin, code: String) throws -> URL {
    let sent = try #require(
      URLComponents(url: auth.authorizationURL, resolvingAgainstBaseURL: false))
    let state = try #require(sent.queryItems?.first { $0.name == "state" }?.value)
    return try #require(
      URL(string: OneDriveCopyLogin.callback + "?code=" + code + "&state=" + state))
  }

  @Test func oneDriveProgressKeepsAcknowledgementAndVerificationDistinct() {
    let events = Mutex<[OneDriveCopyPermit.Phase]>([])
    let meter = CloudCopyProgress(size: 4096) { phase in events.withLock { $0.append(phase) } }
    let start = ContinuousClock.now
    meter.sending(0, at: start)
    for index in 1...299 {
      meter.sending(Int64(index), at: start.advanced(by: .milliseconds(index)))
    }
    meter.sending(299, at: start.advanced(by: .milliseconds(300)))
    meter.sending(299, at: start.advanced(by: .milliseconds(500)))
    meter.sending(90, at: start.advanced(by: .seconds(1)))
    meter.sending(4096, at: start.advanced(by: .seconds(1)))
    meter.sending(4096, at: start.advanced(by: .seconds(2)))
    meter.startReading(at: start.advanced(by: .seconds(3)))
    meter.sending(1024, at: start.advanced(by: .seconds(4)))
    meter.readBytes(512, at: start.advanced(by: .milliseconds(3010)))
    meter.readBytes(0, at: start.advanced(by: .milliseconds(3100)))
    meter.readBytes(0, at: start.advanced(by: .milliseconds(3300)))
    meter.readBytes(2048, at: start.advanced(by: .milliseconds(3301)))
    meter.readBytes(1536, at: start.advanced(by: .milliseconds(3302)))
    meter.readBytes(1024, at: start.advanced(by: .seconds(6)))
    let actual = events.withLock { $0 }
    #expect(
      actual == [
        .sending(0, 4096), .sending(100, 4096), .sending(200, 4096), .sending(299, 4096),
        .awaitingReceipt,
        .verifying(0, 4096), .verifying(512, 4096), .verifying(2560, 4096), .checkingVersion,
      ])
  }

  @Test func oneDrivePartSizesGrowOnlyAfterTwoQuickAcknowledgements() {
    var parts = CloudPartSize()
    let base: Int64 = 5 << 20
    #expect(parts.bytes == base)
    parts.accepted(in: .milliseconds(100))
    #expect(parts.bytes == base)
    parts.accepted(in: .milliseconds(1001))
    parts.accepted(in: .milliseconds(100))
    #expect(parts.bytes == base)
    parts.accepted(in: .seconds(1))
    #expect(parts.bytes == base * 2 && parts.bytes % (320 << 10) == 0)
    #expect(base % (256 << 10) == 0 && parts.bytes % (256 << 10) == 0)
    parts.accepted(in: .seconds(2))
    #expect(parts.bytes == base * 2)
    parts.accepted(in: .milliseconds(2001))
    #expect(parts.bytes == base)
    parts.accepted(in: .zero)
    parts.accepted(in: .seconds(1))
    #expect(parts.bytes == base)
  }

  @Test func oneDriveLoginBoundToTheReviewedDriveAndOneCallback() throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try oneDriveTestAccount(at: root)
    #expect(account.profile.readOnly)
    let mounted = try Storage(account)
    #expect(mounted.offersOneDriveCopy)
    #expect(mounted.matchesOneDriveCopy(account))
    #expect(account.oneDriveCopyAddress == "teste@example.invalid")
    for invalid in [
      "", "../submit", "00000000-0000-0000-0000-000000000000", "HTTPS://example.invalid",
    ] {
      #expect(throws: Failure.self) { try OneDriveCopyLogin(for: account, clientID: invalid) }
    }
    func start() throws -> OneDriveCopyLogin {
      try OneDriveCopyLogin(for: account, clientID: oneDriveTestClient)
    }
    let a = try start()
    let b = try start()
    let uri = try #require(URLComponents(url: a.authorizationURL, resolvingAgainstBaseURL: false))
    let query = Dictionary(
      uniqueKeysWithValues: (uri.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(uri.host == "login.microsoftonline.com" && uri.scheme == "https")
    #expect(uri.path == "/common/oauth2/v2.0/authorize")
    #expect(query["scope"] == "User.Read Files.ReadWrite.AppFolder")
    #expect(query["redirect_uri"] == OneDriveCopyLogin.callback)
    #expect(query["code_challenge_method"] == "S256")
    #expect(query["code_challenge"]?.count == 43 && query["state"]?.count == 43)
    #expect(query["client_secret"] == nil && query["code_verifier"] == nil)
    #expect(a.authorizationURL != b.authorizationURL)
    let reply = try oneDriveReply(a, code: "sample")
    #expect(throws: Failure.self) { try b.consume(reply, for: account, at: .now) }
    #expect(try a.consume(reply, for: account, at: .now) == "sample")
    #expect(throws: Failure.self) { try a.consume(reply, for: account, at: .now) }

    for suffix in [
      "&code=other", "&state=other", "&error=access_denied", "#other", "&access_token=unexpected",
    ] {
      let flow = try start()
      let base = try oneDriveReply(flow, code: "trial")
      let value = try #require(URL(string: base.absoluteString + suffix))
      #expect(throws: Failure.self) { try flow.consume(value, for: account, at: .now) }
    }
    let expired = try start()
    #expect(throws: Failure.self) {
      try expired.consume(
        oneDriveReply(expired, code: "trial"), for: account, at: .now.advanced(by: .seconds(620)))
    }
    var changed = account
    changed.profile.id = UUID()
    #expect(changed.oneDriveCopyAddress == nil)
    #expect(!mounted.matchesOneDriveCopy(changed))
    changed = account
    changed.profile.root = "/another"
    #expect(changed.oneDriveCopyAddress == nil)
    #expect(!mounted.matchesOneDriveCopy(changed))
    changed = account
    changed.profile.readOnly = false
    #expect(changed.oneDriveCopyAddress == nil)
    #expect(!mounted.matchesOneDriveCopy(changed))
    #expect(String(reflecting: a) == "OneDriveCopyLogin")
  }

  @Test func oneDriveGrantRejectsWriteOnOtherFoldersAndRefreshTokens() throws {
    func token(scope: String, extra: String = "") throws -> OneDriveGrant {
      let json = """
        {"access_token":"dummy-123","token_type":"Bearer","expires_in":3600,"scope":"\(scope)"\(extra)}
        """
      return try OneDriveGrant(Data(json.utf8), at: .now)
    }
    let valid = try token(scope: "https://graph.microsoft.com/Files.ReadWrite.AppFolder User.Read")
    try valid.check()
    #expect(String(reflecting: valid) == "OneDriveGrant")
    for scope in [
      "", "User.Read", "Files.ReadWrite.AppFolder", OneDriveCopyLogin.scopes + " Files.Write",
      OneDriveCopyLogin.scopes + " offline_access",
      OneDriveCopyLogin.scopes + " Files.ReadWrite.All",
    ] {
      #expect(throws: Failure.self) { try token(scope: scope) }
    }
    #expect(throws: Failure.self) {
      try token(scope: OneDriveCopyLogin.scopes, extra: ",\"refresh_token\":\"not-permitted\"")
    }
  }

  @Test func oneDriveAliasesAndServiceLinksStayInScope() throws {
    let folder = """
      {"name":"Example","id":"B!test","parentReference":{"driveId":"One"},"folder":{},
      "specialFolder":{"name":"approot"},"webUrl":"https://tenant.sharepoint.com/Apps/Example"}
      """
    let entry = try OneDriveDirectory(Data(folder.utf8), drive: "One")
    #expect(entry.route == "/drives/One/items/B%21test")
    #expect(throws: Failure.self) { try OneDriveDirectory(Data(folder.utf8), drive: "Another") }
    for name in [
      "", "a/b", "a\\b", "a:b", "file.", ".hidden", "~test", "a?b", "a#b", "%2F", "COM1.log",
      "LPT4", "nul.bin", "f\u{202E}oo.zip", " a", "a ", "desktop.ini", "x_vti_a",
    ] {
      #expect(!OneDriveCopyPermit.validName(name))
    }
    #expect(OneDriveCopyPermit.validName("Declaração 2026.pdf"))
    for url in [
      "https://a.up.1drv.com/up/1?token=a%2Fb", "https://tenant.sharepoint.com/download/1",
    ] {
      let link = try OneDriveLink(url, in: entry)
      #expect(link.address == url)
      #expect(String(reflecting: link) == "OneDriveLink")
    }
    for url in [
      "http://a.up.1drv.com/test", "https://1drv.com.evil.invalid/a",
      "https://other.sharepoint.com/a", "https://example.invalid@a.up.1drv.com/x",
      "https://a.up.1drv.com:8080/x", "https://a.up.1drv.com/x#fragment",
      "https://a.up.1drv.com\\x", "https://a.up.1drv.com/%", "https://127.0.0.1/",
    ] {
      #expect(throws: Failure.self) { try OneDriveLink(url, in: entry) }
    }
  }
#endif
