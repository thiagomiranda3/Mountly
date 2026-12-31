import Foundation
import Testing

@testable import MountCore

#if DEBUG
  /// Each stage runs in a dedicated process, with a fresh test account
  /// and a separate loopback authorization. No live user data is read.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CLOUD_ATTEMPT_RESTART"] == "1"))
  func cloudCopyRestartLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let stage = try #require(env["MOUNTLY_CLOUD_ATTEMPT_STAGE"])
    let service = try #require(env["MOUNTLY_CLOUD_ATTEMPT_SERVICE"])
    let port = try #require(UInt16(env["MOUNTLY_CLOUD_ATTEMPT_PORT"] ?? ""))
    let id = try #require(UUID(uuidString: env["MOUNTLY_CLOUD_ATTEMPT_CONNECTION"] ?? ""))
    let root = URL(
      fileURLWithPath: try #require(env["MOUNTLY_CLOUD_ATTEMPT_ROOT"]), isDirectory: true)
    let original = root.appendingPathComponent("original")
    let records: URL
    if stage == "blocked", let full = env["MOUNTLY_CLOUD_ATTEMPT_FULL_VOLUME"] {
      let folder = URL(fileURLWithPath: full, isDirectory: true)
      records = folder.appendingPathComponent("records", isDirectory: true)
    } else {
      records = root.appendingPathComponent("records", isDirectory: true)
    }
    let google = service == "drive"
    let session = service == "dropbox-session"
    let dropbox = service == "dropbox" || session
    try #require(google || dropbox || service == "onedrive")
    var profile = Profile()
    profile.id = id
    profile.kind = google ? .drive : .onedrive
    profile.name = "Crash Lab"
    let draft = Account(profile)
    let account: Account
    if dropbox {
      account = try newCopyAccount(.loopback(port), id: id)
    } else {
      account = try CloudApproval.preview(
        for: draft, base: root.appendingPathComponent(UUID().uuidString)
      ).confirming(draft)
    }
    let mode = dropbox ? (session ? "partreopen" : "relaunch") : (google ? "pending" : "corrupt")
    let name = dropbox ? "Relatório \(mode) 😀.bin" : "Relatório 2026.bin"
    let size = session ? 151 << 20 : (5 << 20) + (dropbox ? 17 : 113)

    if stage == "send" || stage == "blocked" {
      let file = try await CloudCopySource.select(
        original,
        for: dropbox ? .dropbox : (google ? .googleDrive : .oneDrive))
      let event = root.appendingPathComponent(mode)
      try #require(!FileManager.default.fileExists(atPath: event.path))
      let watcher = Task {
        while !Task.isCancelled {
          if FileManager.default.fileExists(atPath: event.path) {
            // The server has accepted all bytes but not sent a reply.
            FileHandle.standardError.write(Data("CLOUD_COPY_COMMITTED_EXIT\n".utf8))
            Darwin._exit(83)
          }
          try await Task.sleep(for: .milliseconds(10))
        }
      }
      defer { watcher.cancel() }
      do {
        if dropbox {
          let lab = DropboxCopyLab(account: account, source: file, records: records)
          _ = try await lab.send(mode)
        } else if google {
          let access = try await simulatedDriveCopy(account, scenario: mode, port: port)
          let permit = try await GoogleDriveCopyPermit.prepare(
            file, as: name, for: account, using: access)
          _ = try await permit.send(for: account, recordingAt: records)
        } else {
          let login = try OneDriveCopyLogin(for: account, clientID: oneDriveTestClient)
          let permit = try await login.approve(
            oneDriveReply(login, code: mode), for: account, via: .loopback(port))
          _ = try await permit.send(file, as: name, for: account, recordingAt: records) { _ in }
        }
        Issue.record("Expected interruption or refusal before final request")
      } catch let failure as Failure where stage == "blocked" && failure.status == 507 {
        print("PASS cloud record unavailable before final request")
      }
      return
    }
    try await recoveredCloudComparison(
      stage, account: account, port: port, records: records, original: original, name: name,
      size: size, changedSize: session ? 1 : size)
  }

  private func recoveredCloudComparison(
    _ stage: String, account: Account, port: UInt16, records: URL, original: URL, name: String,
    size: Int, changedSize: Int
  ) async throws {
    let index = try await CloudCopyRecord.history(for: account.profile.id, base: records)
    try #require(index.total == 1)
    let row = try #require(index.records.first)
    if stage == "damaged" {
      await #expect(throws: Error.self) {
        try await CloudCopyRecord.open(row, for: account, base: records)
      }
      print("PASS damaged cloud attempt refused")
      return
    }
    let record = try await CloudCopyRecord.open(row, for: account, base: records)
    try #require(record.name == name && record.size == size)
    let same = stage == "matching"
    try #require(same || stage == "different")
    if account.profile.kind == .dropbox {
      let check = try await record.dropboxCheck(for: account)
      let result = try await check.compare(for: account)
      try #require(result == (same ? .matches : .differs))
    } else if account.profile.kind == .drive {
      let check = try await record.googleCheck(for: account, clientID: googleDriveFixtureID)
      try #require(check.fileID == "Drive_id_pending")
      let access = try await simulatedDriveCopy(
        account, scenario: same ? "check-same" : "check-different", port: port, checking: check)
      let result = try await check.compare(for: account, using: access)
      try #require(result == (same ? .matches : .different))
    } else {
      let check = try await record.oneDriveCheck(for: account, clientID: oneDriveTestClient)
      let login = try OneDriveCopyLogin(for: account, clientID: oneDriveTestClient, checking: check)
      let permit = try await login.approve(
        oneDriveReply(login, code: same ? "check-same" : "check-other"),
        for: account, via: .loopback(port))
      let result = try await permit.checkAttempt(for: account) { _ in }
      try #require(result == (same ? .matches : .different))
    }
    try #require(try Data(contentsOf: original) == Data(repeating: 90, count: changedSize))
    print("PASS recovered cloud attempt " + stage)
  }
#endif
