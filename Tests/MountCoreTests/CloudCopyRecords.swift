import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private struct CloudRecordFixture {
    let account: Account
    let root: URL
    let base: URL
    let google: GoogleDriveCopyPermit.Check?
    let one: OneDriveCopyPermit.Check?
    let intent: CloudCopyIntent

    init(_ root: URL, google: Bool = true) throws {
      self.root = root
      base = root.appendingPathComponent("CloudChecks.noindex", isDirectory: true)
      let fingerprint = Data(0..<32)
      if google {
        account = try googleDriveTestAccount(at: root)
        let identity = try account.googleDriveCopyIdentity()
        let item = try GoogleDriveAddition(
          GoogleDriveID(reviewed: "Drive_copy_123"), name: "Relatório 12.bin",
          size: 17, fingerprint: fingerprint, owner: identity.subject)
        let check = GoogleDriveCopyPermit.Check(
          connection: account.profile.id, identity: identity, application: googleDriveFixtureID,
          destination: item)
        self.google = check
        one = nil
        intent = CloudCopyIntent(check)
      } else {
        account = try oneDriveTestAccount(at: root)
        let identity = try account.oneDriveCopyIdentity()
        let folder = try OneDriveDirectory(
          drive: #require(identity.drive), id: "id_12!33", name: "App",
          host: "onedrive.live.com")
        let item = try OneDriveAddition(
          "Relatório 12.bin", size: 17, fingerprint: fingerprint, in: folder)
        let check = OneDriveCopyPermit.Check(
          connection: account.profile.id, identity: identity, application: oneDriveTestClient,
          destination: item)
        self.google = nil
        one = check
        intent = CloudCopyIntent(check)
      }
    }
    func writer() throws -> CloudCopyWriter { try CloudCopyWriter(intent, base: base) }
    func page(_ index: Int = 0) async throws -> BatchReceipts.HistoryPage {
      try await CloudCopyRecord.history(for: account.profile.id, index: index, base: base)
    }
    func load(_ row: BatchReceipts.Summary) async throws -> CloudCopyRecord {
      try await CloudCopyRecord.open(row, for: account, base: base)
    }
    func leaveUnconfirmed() throws -> URL { try writer().folder }
  }

  @Test(arguments: [true, false])
  func cloudCopyRecordArchiveNeedsNoLoginAndRejectsReplacement(google: Bool) async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let fixture = try CloudRecordFixture(root, google: google)
    let missing = try await BatchReceipts.archive(base: fixture.base)
    #expect(missing.folders.isEmpty && !fm.fileExists(atPath: fixture.base.path))
    let pending = try fixture.leaveUnconfirmed()
    let group = pending.deletingLastPathComponent()
    let listed = try await BatchReceipts.archive(base: fixture.base)
    let folder = try #require(listed.folders.first)
    let page = try await folder.history()
    let row = try #require(page.records.first)
    #expect(listed.folders.count == 1 && folder.id == fixture.account.profile.id)
    #expect(!listed.unidentified && page.total == 1)
    #expect(try await folder.locate(row).path == pending.path)
    let other = fixture.base.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    let sameName = other.appendingPathComponent(pending.lastPathComponent)
    try fm.createDirectory(at: sameName, withIntermediateDirectories: false)
    let fresh = try await BatchReceipts.archive(base: fixture.base)
    let wrong = try #require(fresh.folders.first { $0.id != folder.id })
    await #expect(throws: Failure.self) { try await wrong.locate(row) }

    // A directory with the same name is not the same receipt.
    let retained = root.appendingPathComponent("retained")
    try fm.moveItem(at: pending, to: retained)
    try fm.createSymbolicLink(at: pending, withDestinationURL: retained)
    await #expect(throws: Failure.self) { try await folder.locate(row) }
    try fm.removeItem(at: pending)
    try fm.createDirectory(at: pending, withIntermediateDirectories: false)
    await #expect(throws: Failure.self) { try await folder.locate(row) }
    try fm.moveItem(at: group, to: root.appendingPathComponent("old-group"))
    try fm.createDirectory(at: group, withIntermediateDirectories: false)
    await #expect(throws: Failure.self) { try await folder.history() }
    #expect(fm.fileExists(atPath: retained.appendingPathComponent(CloudCopyRecord.filename).path))
  }

  @Test(arguments: [true, false])
  func cloudCopyRecordRestoresOnlyAnIndependentComparison(google: Bool) async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try CloudRecordFixture(root, google: google)
    let empty = try await fixture.page()
    #expect(empty.records.isEmpty && !FileManager.default.fileExists(atPath: fixture.base.path))
    let folder = try fixture.leaveUnconfirmed()
    let row = try #require(try await fixture.page().records.first)
    let record = try await fixture.load(row)
    #expect(record.id.uuidString == folder.lastPathComponent)
    #expect(record.name == "Relatório 12.bin" && record.size == 17)
    #expect(String(reflecting: record) == "CloudCopyRecord")
    #expect(String(reflecting: fixture.intent) == "CloudCopyIntent")
    var other = fixture.account
    other.profile.id = UUID()
    await #expect(throws: Error.self) {
      try await CloudCopyRecord.open(row, for: other, base: fixture.base)
    }
    let client = google ? googleDriveFixtureID : oneDriveTestClient
    let identity: CloudIdentity
    if google {
      let recovered = try await record.googleCheck(for: fixture.account, clientID: client)
      #expect(recovered == fixture.google)
      #expect(record.fileID == "Drive_copy_123" && record.folderName == nil)
      identity = recovered.identity
      await #expect(throws: Failure.self) {
        try await record.googleCheck(
          for: fixture.account, clientID: "12345-other.apps.googleusercontent.com")
      }
      await #expect(throws: Failure.self) {
        try await record.oneDriveCheck(for: fixture.account, clientID: oneDriveTestClient)
      }
    } else {
      let recovered = try await record.oneDriveCheck(
        for: fixture.account, clientID: client.uppercased())
      #expect(recovered == fixture.one)
      #expect(record.fileID == nil && record.folderName == "App")
      identity = recovered.identity
      await #expect(throws: Failure.self) {
        try await record.oneDriveCheck(for: fixture.account, clientID: UUID().uuidString)
      }
      await #expect(throws: Failure.self) {
        try await record.googleCheck(for: fixture.account, clientID: googleDriveFixtureID)
      }
    }
    let url = folder.appendingPathComponent(CloudCopyRecord.filename)
    let info = try #require(try FolderCopy.info(url))
    #expect(info.st_mode & 0o777 == 0o600 && info.st_size <= 16 << 10)
    let data = try Data(contentsOf: url)
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
    let text = String(
      decoding: try PropertyListSerialization.data(
        fromPropertyList: plist, format: .xml, options: 0), as: UTF8.self)
    for excluded in [
      client, identity.address, identity.subject, root.path, "token", "client_secret",
      "uploadUrl", "https://", "grant", "refresh",
    ] {
      #expect(!text.contains(excluded))
    }
    #expect(try await fixture.page().total == 1)
    let moved = root.appendingPathComponent("manual")
    try record.moveRecord { try FileManager.default.moveItem(at: $0, to: moved) }
    #expect(try await fixture.page().total == 0)
    #expect(try Data(contentsOf: moved.appendingPathComponent(CloudCopyRecord.filename)) == data)
    await #expect(throws: Error.self) { try await fixture.load(row) }
  }

  @Test(arguments: [0, 1, (4 << 20) + 17])
  func cloudCopyRecordRestoresDropboxContentHashOnly(size: Int) async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let base = root.appendingPathComponent("records", isDirectory: true)
    let file = root.appendingPathComponent("private-source.bin")
    let bytes = Data(repeating: 33, count: size)
    try bytes.write(to: file, options: .withoutOverwriting)
    let source = try await CloudCopySource.select(file, for: .dropbox)
    let account = try newCopyAccount(.loopback(1))
    let owner = try account.dropboxCopyIdentity()
    let key = try #require(owner.appKey)
    let name = "Relato\u{301}rio 🗂.bin"
    let review = try DropboxCopyReview(source, as: name, for: account)
    let intent = try CloudCopyIntent(review)
    let folder = try CloudCopyWriter(intent, base: base).folder
    try FileManager.default.removeItem(at: file)
    let page = try await CloudCopyRecord.history(for: account.profile.id, base: base)
    let row = try #require(page.records.first)
    let record = try await CloudCopyRecord.open(row, for: account, base: base)
    let restored = try await record.dropboxCheck(for: account)
    #expect(record.name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8))
    #expect(record.size == Int64(size) && record.fileID == nil && record.folderName == nil)
    #expect(restored.destination.contentHash == source.dropboxHash)
    #expect(restored.destination.hash == review.destination.hash)
    #expect(restored.connection == account.profile.id)
    #expect(String(reflecting: restored) == "DropboxCopyReview")
    await #expect(throws: Failure.self) {
      try await record.googleCheck(for: account, clientID: googleDriveFixtureID)
    }
    let wrongApp = CloudIdentity(
      provider: .dropbox, subject: owner.subject, address: owner.address,
      drive: nil, appKey: "exampleAppKey321")
    let wrongUser = CloudIdentity(
      provider: .dropbox, subject: "dbid:Example-dummy_52341",
      address: owner.address, drive: nil, appKey: key)
    for replacement in [wrongApp, wrongUser] {
      var other = account
      other.dropboxAccess = DropboxAccess(
        owner: account.profile.id, identity: replacement,
        refresh: "fixture", api: .loopback(1))
      _ = try other.dropboxCopyIdentity()
      await #expect(throws: Failure.self) {
        try await CloudCopyRecord.open(row, for: other, base: base)
      }
      await #expect(throws: Failure.self) {
        try await record.dropboxCheck(for: other)
      }
    }
    let url = folder.appendingPathComponent(CloudCopyRecord.filename)
    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
    let text = String(
      decoding: try PropertyListSerialization.data(
        fromPropertyList: plist, format: .xml, options: 0), as: UTF8.self)
    for privateValue in [
      key, owner.subject, owner.address, "refresh-reader", file.path,
      file.lastPathComponent, "Dropbox-API-Arg", "strict_conflict", "autorename",
    ] {
      #expect(!text.contains(privateValue))
    }
    let badHash = Data(repeating: 0, count: 32)
    for invalid in [-1, 0, CloudCopySource.dropboxLimit + 1] {
      #expect(throws: Failure.self) {
        try DropboxCopyTarget(name, size: invalid, contentHash: badHash)
      }
    }
    #expect(throws: Failure.self) { try DropboxCopyTarget(name, size: 1, contentHash: Data()) }
  }

  @Test func cloudCopyRecordExcludesOtherWritersAndReleasesVerifiedResults() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try CloudRecordFixture(root)
    let writer = try fixture.writer()
    let row = try #require(try await fixture.page().records.first)
    await #expect(throws: Failure.self) { try await fixture.load(row) }
    writer.finish()
    #expect(try await fixture.page().total == 0)
    #expect(!FileManager.default.fileExists(atPath: writer.folder.path))
    #expect(throws: CancellationError.self) {
      try CloudCopyWriter.prepare(fixture.intent, base: fixture.base) {
        throw CancellationError()
      }
    }
    #expect(try await fixture.page().total == 0)
    let other = try fixture.writer()
    let extra = other.folder.appendingPathComponent("preserve")
    try Data("keep".utf8).write(to: extra, options: .withoutOverwriting)
    other.finish()
    #expect(try Data(contentsOf: extra) == Data("keep".utf8))
    #expect(try await fixture.page().total == 1)
  }

  @Test func cloudCopyRecordStopsBeforeCommitIfItCannotPersist() throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try CloudRecordFixture(root)
    try Data("keep".utf8).write(to: fixture.base, options: .withoutOverwriting)
    var reached = false
    do {
      _ = try CloudCopyWriter.prepare(fixture.intent, base: fixture.base) { reached = true }
      Issue.record("Publication admitted without recording the intent")
    } catch let error as Failure { #expect(error.status == 507) }
    #expect(!reached)
    #expect(try Data(contentsOf: fixture.base) == Data("keep".utf8))
  }

  @Test(arguments: ["unsealed", "corrupt", "moved", "extra", "symlink", "linked", "writer"])
  func cloudCopyRecordNeverFollowsOrDiscardsAChangedReference(mode: String) async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try CloudRecordFixture(root)
    let folder = try fixture.leaveUnconfirmed()
    let row = try #require(try await fixture.page().records.first)
    let record = try await fixture.load(row)
    let file = folder.appendingPathComponent(CloudCopyRecord.filename)
    let other = root.appendingPathComponent("other")
    let bytes = try Data(contentsOf: file)
    let fm = FileManager.default
    switch mode {
    case "unsealed": try bytes.write(to: file, options: .atomic)
    case "corrupt":
      let handle = try FileHandle(forWritingTo: file)
      try handle.write(contentsOf: Data([bytes[0] ^ 1]))
      try handle.close()
    case "moved":
      try fm.moveItem(at: folder, to: other)
      try fm.copyItem(at: other, to: folder)
    case "extra":
      try bytes.write(to: folder.appendingPathComponent("extra"), options: .withoutOverwriting)
    case "symlink":
      try fm.moveItem(at: file, to: other)
      try fm.createSymbolicLink(at: file, withDestinationURL: other)
    case "linked": try fm.linkItem(at: file, to: other)
    default:
      let writer = folder.appendingPathComponent("writer.lock")
      try fm.moveItem(at: writer, to: other)
      try Data().write(to: writer, options: .withoutOverwriting)
    }
    if mode != "extra" {
      await #expect(throws: Error.self) { try await fixture.load(row) }
      await #expect(throws: Error.self) {
        try await record.googleCheck(for: fixture.account, clientID: googleDriveFixtureID)
      }
    }
    var moved = false
    #expect(throws: Error.self) { try record.moveRecord { _ in moved = true } }
    #expect(!moved && fm.fileExists(atPath: folder.path))
    if mode == "symlink" || mode == "linked" { #expect(try Data(contentsOf: other) == bytes) }
  }
#endif
