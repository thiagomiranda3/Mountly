import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private let generated = "1a23456789BCde_-"
  private let generatedIDs = """
    {"kind":"drive#generatedIds","ids":["\(generated)"],"space":"drive"}
    """

  @Test func googleDriveIDsAndNamesAreNotInterchangeable() throws {
    let id = try GoogleDriveID(Data(generatedIDs.utf8))
    #expect(id.value == generated)
    for raw in [
      generatedIDs.replacingOccurrences(of: "drive#generatedIds", with: "file"),
      generatedIDs.replacingOccurrences(of: "drive\"", with: "appDataFolder\""),
      generatedIDs.replacingOccurrences(of: generated, with: "\(generated)\",\"two"),
      generatedIDs.replacingOccurrences(of: generated, with: "root"),
      generatedIDs.replacingOccurrences(of: generated, with: "generateIds"),
      generatedIDs.replacingOccurrences(of: generated, with: "appDataFolder"),
      generatedIDs.replacingOccurrences(of: generated, with: "123456789/abc"),
      generatedIDs.replacingOccurrences(of: generated, with: "123456789%20abc"),
    ] {
      #expect(throws: Failure.self) { try GoogleDriveID(Data(raw.utf8)) }
    }
    #expect(
      try GoogleDriveAddition.fileName("Cafe\u{301} #1.bin").utf8.elementsEqual("Café #1.bin".utf8))
    for bad in [
      "", ".", "..", ".hidden", ".\u{301}hidden", "a/\u{301}b", "c:\u{301}a", "a\\b", "a\nb", "a.",
      " a", "a ", "a\u{2066}b", String(repeating: "é", count: 128),
    ] {
      #expect(!GoogleDriveCopyPermit.validName(bad))
    }
  }

  @Test func googleDriveSessionUsesOnlyTheExactUploadEndpoint() throws {
    let host = "https://www.googleapis.com"
    let path = "/upload/drive/v3/files"
    let query = "?uploadType=resumable&upload_id=trial-123456"
    let url = host + path + query
    let link = try GoogleDriveUpload(url)
    #expect(String(reflecting: link) == "GoogleDriveUpload")
    _ = try GoogleDriveUpload(url + "&fields=" + escape(GoogleDriveVersion.fields))
    for wrong in [
      "http://www.googleapis.com" + path + query, host + ".example.invalid" + path + query,
      host + "@example.invalid" + path + query, host + ":443" + path + query,
      host + "/drive/v3/files" + query,
      host + path + "/../files" + query, url + "#part", url + "&fields=id", url + "&key=test",
      url + "&upload_id=another", url + "&uploadType=resumable", url + "&%75pload_id=test",
      url + "%0A", url + "%2F", url + "&", url + "\u{0}",
      url + String(repeating: "a", count: 16384),
    ] {
      #expect(throws: Failure.self) { try GoogleDriveUpload(wrong) }
    }
  }

  @Test func googleDriveVersionRequiresTheReviewedIdentityAndBinaryRevision() throws {
    let file = try GoogleDriveID(Data(generatedIDs.utf8))
    let name = "Café.bin"
    func version(_ override: [String: Any]) throws -> GoogleDriveVersion {
      let item: [String: Any] = [
        "id": generated, "name": name, "size": "2", "mimeType": "application/octet-stream",
        "ownedByMe": true, "owners": [["permissionId": "test"]], "trashed": false,
        "parents": ["parent_123"], "version": "2", "headRevisionId": "v1",
      ]
      let data = try JSONSerialization.data(
        withJSONObject: item.merging(override) { _, new in new })
      return try GoogleDriveVersion(data, file: file, name: name, owner: "test")
    }
    let expected = try version([:])
    #expect(try version(["version": "3"]) != expected)
    #expect(try version(["headRevisionId": "v2"]) != expected)
    #expect(try version(["parents": ["parent_124"]]) != expected)
    let bad: [[String: Any]] = [
      ["id": generated + "X"], ["name": "Cafe\u{301}.bin"], ["name": "other.bin"], ["size": "-2"],
      ["mimeType": "application/vnd.google-apps.shortcut"], ["owners": [["permissionId": "other"]]],
      ["ownedByMe": false], ["trashed": true], ["driveId": "shared"], ["headRevisionId": ""],
      ["version": "-1"], ["version": "00"], ["parents": []], ["parents": [generated]],
      ["parents": ["parent_123", "parent_124"]],
      ["sha256Checksum": String(repeating: "z", count: 64)],
    ]
    for change in bad { #expect(throws: Failure.self) { try version(change) } }
  }

  @Test func googleDriveClientChecksMountsAtSelectionAndBeforeConsent() async throws {
    let root = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "client.json")
    try Data(googleDriveRegistration.utf8).write(to: file, options: .withoutOverwriting)
    await #expect(throws: Failure.self) {
      try await GoogleDriveRegistration(file, excluding: [root])
    }
    let registration = try await GoogleDriveRegistration(file, excluding: [])
    #expect(throws: Failure.self) { try registration.requireLocal(excluding: [root]) }
    await #expect(throws: Failure.self) { try await registration.open(excluding: [root]) }
    #expect(try await registration.open(excluding: []).id == googleDriveFixtureID)
  }

  @Test func googleDriveRefusesToUploadItsClientJSONUnderAnotherName() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try googleDriveTestAccount(at: root)
    let first = root.appendingPathComponent("registration.json")
    let second = root.appendingPathComponent("renamed.txt")
    try Data(googleDriveRegistration.utf8).write(to: first, options: .withoutOverwriting)
    try FileManager.default.copyItem(at: first, to: second)
    let client = try await GoogleDriveRegistration(first)
    let file = try await CloudCopySource.select(second, for: .googleDrive)
    #expect(!client.allows(file))
    let verified = try await client.open()
    #expect(verified.id == googleDriveFixtureID)
    #expect(String(reflecting: client) == "GoogleDriveRegistration")
    let changed = googleDriveRegistration.replacingOccurrences(
      of: "fixture-only", with: "another-test")
    try Data(changed.utf8).write(to: first, options: .atomic)
    await #expect(throws: Failure.self) { try await client.open() }
    let access = try await simulatedDriveCopy(account)
    do {
      _ = try await GoogleDriveCopyPermit.prepare(
        file, as: "notes.txt", for: account, using: access)
      Issue.record("OAuth registration accepted as file")
    } catch let problem as Failure { #expect(problem.status == 400) }
  }

  @Test func googleDriveCannotUploadASecondClientEvenAfterSwitchingRegistrations() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try googleDriveTestAccount(at: root)
    let first = root.appendingPathComponent("client.json")
    let second = root.appendingPathComponent("notes.txt")
    let document = root.appendingPathComponent("document.json")
    try Data(googleDriveRegistration.utf8).write(to: first, options: .withoutOverwriting)
    let alternate = googleDriveRegistration.replacingOccurrences(
      of: googleDriveFixtureID, with: "123456789012-second.apps.googleusercontent.com")
    try Data(alternate.utf8).write(to: second, options: .withoutOverwriting)
    let client = try await GoogleDriveRegistration(first)
    let other = try await GoogleDriveRegistration(second)
    #expect(other.id != client.id)
    let file = try await CloudCopySource.select(second, for: .googleDrive)
    #expect(!client.allows(file) && !other.allows(file))
    let access = try await simulatedDriveCopy(account)
    do {
      _ = try await GoogleDriveCopyPermit.prepare(
        file, as: "notes.txt", for: account, using: access)
      Issue.record("Second desktop client accepted as file")
    } catch let problem as Failure { #expect(problem.status == 400) }
    try Data(#"{"installed":{"title":"notes","client_id":"example"}}"#.utf8)
      .write(to: document, options: .withoutOverwriting)
    let notes = try await CloudCopySource.select(document, for: .googleDrive)
    #expect(client.allows(notes) && other.allows(notes))
  }

  @Test func googleDriveRejectsSelectionForAnotherProviderBeforeReservingAnID() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try googleDriveTestAccount(at: root)
    let url = root.appendingPathComponent("local.bin")
    try Data().write(to: url, options: .withoutOverwriting)
    await #expect(throws: Failure.self) { try await CloudCopySource.select(url, for: .googleDrive) }
    try Data([1]).write(to: url)
    for provider in [CloudCopySource.Service.oneDrive, .dropbox] {
      let file = try await CloudCopySource.select(url, for: provider)
      let access = try await simulatedDriveCopy(account)
      await #expect(throws: Failure.self) {
        try await GoogleDriveCopyPermit.prepare(
          file, as: "test", for: account, using: access)
      }
      #expect(throws: Failure.self) { try access.claim(for: account) }
    }
  }
#endif
