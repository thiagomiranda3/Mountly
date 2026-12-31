import Foundation
import Testing

@testable import MountCore

#if DEBUG
  let googleDriveFixtureID = "123456789012-testclient.apps.googleusercontent.com"
  let googleDriveRegistration = """
    {"installed":{"client_id":"\(googleDriveFixtureID)","client_secret":"fixture-only",
    "auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token",
    "redirect_uris":["http://localhost"]}}
    """

  func googleDriveTestAccount(at root: URL) throws -> Account {
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    var profile = Profile()
    profile.kind = .drive
    profile.name = "My Drive"
    let draft = Account(profile)
    return try CloudApproval.preview(for: draft, base: root.appendingPathComponent("login"))
      .confirming(draft)
  }

  @Test func googleDriveRegistrationAndCopyAccountAreBoundToTheLocalSelection() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try googleDriveTestAccount(at: root)
    let mounted = try Storage(account)
    #expect(mounted.cloudCopyService == .googleDrive && mounted.matchesCloudCopy(account))
    var revised = account
    revised.profile.catalogRevision = UUID()
    #expect(!mounted.matchesCloudCopy(revised))
    #expect(account.googleDriveCopyAddress == "teste@example.invalid")
    #expect(account.profile.readOnly && account.oneDriveCopyAddress == nil)
    var changed = account
    changed.profile.id = UUID()
    #expect(changed.googleDriveCopyAddress == nil)
    changed = account
    changed.profile.root = "Elsewhere"
    #expect(changed.googleDriveCopyAddress == nil)
    changed = account
    changed.profile.readOnly = false
    #expect(changed.googleDriveCopyAddress == nil)
    let path = root.appendingPathComponent("fixture.json")
    try Data(googleDriveRegistration.utf8).write(to: path, options: .withoutOverwriting)
    let client = try await GoogleDriveClient.read(path)
    #expect(client.id == googleDriveFixtureID)
    #expect(String(reflecting: client) == "GoogleDriveClient")
    for bad in [
      "", "{}", googleDriveRegistration.replacingOccurrences(of: "installed", with: "web"),
      googleDriveRegistration.replacingOccurrences(
        of: "http://localhost", with: "https://example.invalid"),
      googleDriveRegistration.replacingOccurrences(
        of: "accounts.google.com", with: "example.invalid"),
      googleDriveRegistration.replacingOccurrences(
        of: "oauth2.googleapis.com", with: "example.invalid"),
      googleDriveRegistration.replacingOccurrences(of: googleDriveFixtureID, with: "anything"),
      String(repeating: " ", count: 65536) + googleDriveRegistration,
    ] {
      #expect(throws: Failure.self) { try GoogleDriveClient(Data(bad.utf8)) }
    }
    let link = root.appendingPathComponent("linked.json")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
    await #expect(throws: Error.self) { try await GoogleDriveClient.read(link) }
  }

  @Test func googleDriveCallbackRecognizesTheExpectedReturnOnly() {
    let delivered = "/?state=token&code=4%2Ftest%2Bvalue&scope=x&authuser=0&prompt=select_account"
    #expect(GoogleDriveBrowser.answer(delivered, state: "token") == .code("4/test+value"))
    #expect(
      GoogleDriveBrowser.answer("/?state=token&error=access_denied", state: "token") == .denied)
    #expect(GoogleDriveBrowser.answer("/?state=token&error=other", state: "token") == .failure)
    for unrelated in [
      "/favicon.ico", "/?state=other&code=test", "/?code=test", "/?state=token&code=",
      "/?state=token&code=bad%0A", "/?state=token&code=bad%00", "/?state=token&code=%xx",
      "/other" + delivered, "https://example.invalid" + delivered,
      delivered + "&code=bad", delivered + "&state=token",
      delivered + "&error=denied", delivered + "&access_token=unexpected",
      delivered + "&iss=https://example.invalid", delivered + "#fragment",
    ] {
      #expect(GoogleDriveBrowser.answer(unrelated, state: "token") == nil)
    }
  }

  private struct ReturnTrial {
    let client: GoogleDriveClient
    let browser: GoogleDriveBrowser
    let job: Task<GoogleDriveBrowser.Answer, Error>
    let redirect: String
    let state: String
    let challenge: String

    static func begin(timeout: Duration = .seconds(8)) async throws -> ReturnTrial {
      let client = try GoogleDriveClient(Data(googleDriveRegistration.utf8))
      let browser = try GoogleDriveBrowser(client)
      let (events, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingOldest(1))
      let job = Task {
        defer { signal.finish() }
        return try await browser.authorize(timeout: timeout) { url in
          signal.yield(url)
          return true
        }
      }
      var it = events.makeAsyncIterator()
      let address = try #require(await it.next())
      let uri = try #require(URLComponents(url: address, resolvingAgainstBaseURL: false))
      let fields = Dictionary(
        uniqueKeysWithValues: (uri.queryItems ?? []).map { ($0.name, $0.value ?? "") })
      #expect(uri.scheme == "https" && uri.host == "accounts.google.com")
      #expect(uri.path == "/o/oauth2/v2/auth" && fields["client_id"] == client.id)
      #expect(fields["scope"] == "https://www.googleapis.com/auth/drive.file")
      #expect(fields["response_type"] == "code" && fields["code_challenge_method"] == "S256")
      #expect(fields["client_secret"] == nil && fields["code_verifier"] == nil)
      let redirect = try #require(fields["redirect_uri"])
      try #require(redirect.hasPrefix("http://127.0.0.1:") && redirect.hasSuffix("/"))
      return try ReturnTrial(
        client: client, browser: browser, job: job, redirect: redirect,
        state: #require(fields["state"]), challenge: #require(fields["code_challenge"]))
    }

    func submit(_ values: String) async -> Int {
      guard let url = URL(string: redirect + "?" + values), url.host == "127.0.0.1" else {
        return -1
      }
      let config = URLSessionConfiguration.ephemeral
      config.connectionProxyDictionary = [:]
      config.timeoutIntervalForRequest = 2
      let session = URLSession(configuration: config)
      defer { session.invalidateAndCancel() }
      guard let (data, response) = try? await session.data(from: url),
        let http = response as? HTTPURLResponse
      else { return 0 }
      #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
      let body = String(decoding: data, as: UTF8.self)
      #expect(!body.contains("example-code") && !body.contains(state))
      return http.statusCode
    }
  }

  @Test func googleDriveLoopbackReceivesOneCodeAndCloses() async throws {
    let trial = try await ReturnTrial.begin()
    defer { trial.job.cancel() }
    #expect(await trial.submit("state=other&code=unused") == 400)
    await #expect(throws: Failure.self) { try await trial.browser.authorize { _ in false } }
    async let first = trial.submit("state=\(trial.state)&code=example-code-one")
    async let second = trial.submit("state=\(trial.state)&code=example-code-two")
    let codes = await [first, second]
    #expect(codes.filter { $0 == 200 }.count == 1)
    let response = try await trial.job.value
    #expect(response.redirect == trial.redirect && response.code.hasPrefix("example-code-"))
    #expect(BrowserProof.challenge(response.verifier) == trial.challenge)
    #expect(String(reflecting: response) == "GoogleDriveBrowser.Answer")
    #expect(await trial.submit("state=\(trial.state)&code=late") == 0)
    let form = Dictionary(uniqueKeysWithValues: trial.client.fields(for: response))
    #expect(form["code"] == response.code && form["code_verifier"] == response.verifier)
    #expect(form["client_secret"] == "fixture-only")
  }

  @Test func googleDriveLoopbackClosesOnDenialCancellationAndTimeout() async throws {
    let denied = try await ReturnTrial.begin()
    #expect(await denied.submit("state=\(denied.state)&error=access_denied") == 200)
    await #expect(throws: CancellationError.self) { try await denied.job.value }
    #expect(await denied.submit("state=\(denied.state)&code=late") == 0)
    let cancelled = try await ReturnTrial.begin()
    cancelled.job.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.job.value }
    #expect(await cancelled.submit("state=\(cancelled.state)&code=late") == 0)
    let expired = try await ReturnTrial.begin(timeout: .milliseconds(100))
    await #expect(throws: Failure.self) { try await expired.job.value }
    #expect(await expired.submit("state=\(expired.state)&code=late") == 0)
    #expect(expired.state != denied.state && denied.challenge != cancelled.challenge)
  }

  func simulatedDriveCopy(
    _ account: Account, mode: String = "ok", scenario: String = "unit", port: UInt16 = 0,
    checking attempt: GoogleDriveCopyPermit.Check? = nil, owner: String = "test"
  ) async throws
    -> GoogleDriveCopyAccess
  {
    let registration = try GoogleDriveClient(Data(googleDriveRegistration.utf8))
    let answer = GoogleDriveBrowser.Answer(
      code: "example/code", redirect: "http://127.0.0.1:54321/", verifier: "fake-verifier")
    return try await GoogleDriveCopyAccess.exchange(
      answer, client: registration, for: account, checking: attempt, api: .loopback(port)
    ) {
      request in
      if request.url?.host == "oauth2.googleapis.com" {
        guard request.httpMethod == "POST",
          request.url?.absoluteString == "https://oauth2.googleapis.com/token",
          request.value(forHTTPHeaderField: "Authorization") == nil,
          !request.httpShouldHandleCookies, let body = request.httpBody
        else { throw Failure("Invalid token request") }
        let form = String(decoding: body, as: UTF8.self)
        #expect(form.contains("client_id=" + googleDriveFixtureID))
        #expect(form.contains("code_verifier=fake-verifier"))
        #expect(!form.contains("refresh_token="))
        let scope =
          GoogleDriveBrowser.scope
          + (mode == "wide" ? " https://www.googleapis.com/auth/drive" : "")
        return try JSONSerialization.data(withJSONObject: [
          "access_token": "google-test." + scenario,
          "token_type": mode == "denied" ? "unsupported" : "Bearer",
          "scope": scope,
          "expires_in": mode == "expired" ? 30 : 3600, "refresh_token": "never-retained",
        ])
      }
      guard request.httpMethod == "GET", request.url?.host == "www.googleapis.com",
        request.url?.path == "/drive/v3/about",
        request.value(forHTTPHeaderField: "Authorization") == "Bearer google-test." + scenario,
        !request.httpShouldHandleCookies, request.httpBody == nil
      else { throw Failure("Unexpected Google identity request") }
      let address =
        mode == "address"
        ? "outro@example.invalid"
        : (owner == "test" ? "teste@example.invalid" : owner + "@example.invalid")
      return try JSONSerialization.data(withJSONObject: [
        "user": [
          "permissionId": mode == "owner" ? "another" : owner, "emailAddress": address,
        ]
      ])
    }
  }

  @Test func googleDriveCopyRefusesChangedIdentityExcessScopeAndReuse() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try googleDriveTestAccount(at: root)
    for mode in ["owner", "address", "expired", "wide", "denied"] {
      await #expect(throws: Failure.self) { try await simulatedDriveCopy(account, mode: mode) }
    }
    let grant = try await simulatedDriveCopy(account)
    #expect(
      grant.address == account.googleDriveCopyAddress && grant.application == googleDriveFixtureID)
    #expect(String(reflecting: grant) == "GoogleDriveCopyAccess")
    var replaced = account
    replaced.profile.id = UUID()
    #expect(throws: Failure.self) { try grant.claim(for: replaced) }
    #expect(throws: Failure.self) { try grant.claim(for: account) }

    let concurrent = try await simulatedDriveCopy(account)
    let count = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
      for _ in 0..<16 {
        group.addTask {
          guard let first = try? concurrent.claim(for: account) else { return false }
          #expect(String(reflecting: first) == "GoogleDriveGrant")
          #expect(throws: Failure.self) { try first.check(at: first.expires) }
          return true
        }
      }
      var claimed = 0
      for await result in group where result { claimed += 1 }
      return claimed
    }
    #expect(count == 1)
    #expect(account.profile.readOnly)
  }

  @Test func googleDriveBrowserReportsLaunchFailure() async throws {
    let client = try GoogleDriveClient(Data(googleDriveRegistration.utf8))
    let browser = try GoogleDriveBrowser(client)
    await #expect(throws: Failure.self) { try await browser.authorize { _ in false } }
  }
#endif
