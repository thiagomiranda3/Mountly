import Foundation
import Testing

@testable import MountCore

private let fakeBearer = "fixture.temporary-key+test/only=="

private func grant(
  _ provider: Provider, token: String = fakeBearer, remote: String = "Local",
  fields: [String: String] = [:]
) throws -> Data {
  let oauth = try JSONEncoder().encode([
    "access_token": token, "token_type": "Bearer", "refresh_token": "unused-example",
  ])
  var values = [
    "type": provider.rcloneType ?? "other", "token": String(decoding: oauth, as: UTF8.self),
  ]
  if provider == .drive { values["scope"] = "drive.readonly" }
  if provider == .onedrive {
    values["access_scopes"] = "Files.Read User.Read offline_access"
    values["drive_id"] = "Drive1"
    values["drive_type"] = "personal"
  }
  return try JSONEncoder().encode([remote: values.merging(fields) { _, v in v }])
}

private func exampleConsent(_ provider: Provider) throws -> CloudConsent {
  try CloudConsent(grant(provider), remote: "Local", provider: provider)
}

@Test func cloudIdentityUsesOnlyTheRequestedAccountAndProvider() async throws {
  for provider in Provider.allCases {
    let data = try grant(provider)
    if !provider.supportsBrowserLogin {
      #expect(provider.loginParameters.isEmpty)
      #expect(throws: Failure.self) {
        _ = try CloudConsent(data, remote: "Local", provider: provider)
      }
      continue
    }
    let consent = try exampleConsent(provider)
    #expect(!String(reflecting: consent).contains(fakeBearer))
    #expect(!provider.loginParameters.joined().contains("Write"))
    let identity = try await consent.identify { request in
      let url = try #require(request.url)
      #expect(url.scheme == "https")
      #expect(!url.absoluteString.contains(fakeBearer))
      #expect(request.httpMethod == "GET")
      #expect(request.httpBody == nil)
      #expect(!request.httpShouldHandleCookies)
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + fakeBearer)
      switch (provider, url.host, url.path) {
      case (.drive, "www.googleapis.com", "/drive/v3/about"):
        return Data(
          #"{"user":{"permissionId":"subject1","emailAddress":"test@example.invalid"}}"#.utf8)
      case (.onedrive, "graph.microsoft.com", "/v1.0/me"):
        return Data(
          #"{"id":"subject1","mail":null,"userPrincipalName":"test@example.invalid"}"#.utf8)
      case (.onedrive, "graph.microsoft.com", "/v1.0/me/drive"):
        return Data(#"{"id":"Drive1","driveType":"personal"}"#.utf8)
      default:
        Issue.record("Unexpected provider URL")
        return Data()
      }
    }
    #expect(identity.address == "test@example.invalid" && identity.subject == "subject1")
    #expect(identity.provider == provider)
    #expect(identity.drive == (provider == .drive ? nil : "Drive1"))
    #expect(try JSONEncoder().encode(identity).range(of: Data(fakeBearer.utf8)) == nil)
  }
}

@Test func cloudIdentityRejectsExtraScopesWrongSectionsAndUnexpectedSettings() throws {
  for provider in [Provider.drive, .onedrive] {
    var bad: [Data] = [
      Data(), Data(repeating: 65, count: (128 << 10) + 1), try grant(provider, remote: "local"),
      try grant(provider, token: ""), try grant(provider, token: "bad\r\nfield"),
      try grant(provider, token: String(repeating: "a", count: 16385)),
      try grant(provider, fields: ["token": "{}"]),
      try grant(provider, fields: ["type": "dropbox"]),
      try grant(provider, fields: ["auth_url": "https://example.invalid"]),
      try grant(provider, fields: ["remote": "other:"]),
      try grant(provider, fields: ["token_url": "https://example.invalid"]),
    ]
    if provider == .drive {
      bad += [
        try grant(provider, fields: ["scope": "drive.readonly,drive.file"]),
        try grant(provider, fields: ["team_drive": "not-empty"]),
      ]
    } else {
      bad += [
        try grant(provider, fields: ["access_scopes": "Files.ReadWrite.All offline_access"]),
        try grant(provider, fields: ["drive_type": "documentLibrary"]),
        try grant(provider, fields: ["drive_id": ""]),
      ]
    }
    let one = try JSONDecoder().decode([String: [String: String]].self, from: grant(provider))
    bad.append(try JSONEncoder().encode(one.merging(["extra": ["type": "local"]]) { _, x in x }))
    for data in bad {
      do {
        _ = try CloudConsent(data, remote: "Local", provider: provider)
        Issue.record("Accepted an invalid authorization")
      } catch {
        #expect(error.localizedDescription == CloudIdentity.unverified.localizedDescription)
      }
    }
  }
}

@Test func cloudIdentityRefusesTheWrongDriveAndDoesNotLeakAPIFailures() async throws {
  let consent = try exampleConsent(.onedrive)
  for answer in [
    #"{"id":"drive1","driveType":"personal"}"#,
    #"{"id":"Drive1","driveType":"business"}"#, "{}", "not JSON",
    String(repeating: " ", count: CloudConsent.responseLimit)
      + #"{"id":"Drive1","driveType":"personal"}"#,
    "network",
  ] {
    do {
      _ = try await consent.identify { req in
        if req.url?.path == "/v1.0/me" {
          return Data(#"{"id":"one","mail":"user@example.invalid"}"#.utf8)
        }
        if answer == "network" { throw Failure("simulated " + fakeBearer) }
        return Data(answer.utf8)
      }
      Issue.record("Accepted an unconfirmed drive")
    } catch {
      #expect(error.localizedDescription == CloudIdentity.unverified.localizedDescription)
    }
  }
  let interrupted = Task {
    try await consent.identify { _ in
      withUnsafeCurrentTask { $0?.cancel() }
      return Data(#"{"id":"one","mail":"user@example.invalid"}"#.utf8)
    }
  }
  await #expect(throws: CancellationError.self) { _ = try await interrupted.value }
}

@Test func cloudIdentityUsesStableIdentifiersAndSafeConfirmationText() throws {
  func sample(_ id: String = "ID", _ email: String = "a@example.invalid", _ home: String? = "F")
    -> CloudIdentity
  {
    CloudIdentity(provider: .onedrive, subject: id, address: email, drive: home)
  }
  let saved = sample()
  try saved.validate()
  #expect(saved.sameAccount(as: sample("ID", "changed@example.invalid")))
  #expect(!saved.sameAccount(as: sample("id")))
  #expect(!saved.sameAccount(as: sample("ID", "a@example.invalid", "f")))
  for text in [
    "", "untitled", "@", "a@a@b", "a@one\nb", "a\u{202E}b@example.invalid",
    "a\u{200B}@example.invalid",
  ] {
    #expect(throws: Failure.self) { try sample("ID", text).validate() }
  }
  #expect(throws: Failure.self) { try sample("").validate() }
  #expect(throws: Failure.self) { try sample("ID", "a@b", nil).validate() }
}
