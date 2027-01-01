#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  private struct FailedFinderSave {
    let profile = Profile()
    let root = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    let name = "Fotos/Café.txt"

    func make(_ bytes: Data) throws -> (Journal, PendingUpload, FinderRecovery) {
      let log = try Journal(
        profile: profile, path: name, size: Int64(bytes.count), version: "",
        base: root.appending(path: "Pending"))
      let writer = try JournalWriter(log)
      try writer.write(contentsOf: bytes)
      try writer.finish()
      try log.beginUpload(log.files.verifiedDigest(log.file))
      try log.record("conflict")
      let record = try PendingUpload(folder: log.folder)
      let copy = try #require(FinderRecovery(verified: record, bytes: Int64(bytes.count)))
      return (log, record, copy)
    }
  }

  @Test func finderRecoveryKeepsTheSelectedEditionAndExactPath() async throws {
    let f = FailedFinderSave()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let data = Data("earlier edit".utf8)
    let (_, record, first) = try f.make(data)
    let (_, newer, second) = try f.make(Data("latest edit".utf8))
    #expect(first.matches(f.profile.id, path: f.name))
    #expect(!first.matches(UUID(), path: f.name))
    #expect(!first.matches(f.profile.id, path: f.name.decomposedStringWithCanonicalMapping))
    #expect(first.suggestedName == "Café.txt")
    let folder = try await LocalCopyFolder.inspect(f.root)
    let target = f.root.appending(path: "rescue")
    try first.export(to: target, in: folder)
    #expect(throws: (any Error).self) { try second.export(to: target, in: folder) }
    #expect(try Data(contentsOf: target) == data)
    #expect(try PendingUpload(folder: record.id) == record)
    #expect(try PendingUpload(folder: newer.id) == newer)
    #expect(try record.hasVerifiedPayload())
    #expect(try newer.hasVerifiedPayload())
  }

  @Test func finderRecoveryRefusesChangedBytesOrRecordBeforePublishing() async throws {
    let f = FailedFinderSave()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let data = Data(repeating: 17, count: 131073)
    let (log, record, copy) = try f.make(data)
    let target = f.root.appending(path: "rescue")
    let folder = try await LocalCopyFolder.inspect(f.root)
    let wrong = try #require(FinderRecovery(verified: record, bytes: 131072))
    #expect(throws: (any Error).self) { try wrong.export(to: target, in: folder) }
    ExportFile.$intercept.withValue({ point, _ in
      if point == .writing { try log.record("unconfirmed") }
    }) {
      #expect(throws: (any Error).self) { try copy.export(to: target, in: folder) }
    }
    #expect(try PendingUpload(folder: log.folder).state == "unconfirmed")
    #expect(throws: (any Error).self) { try copy.export(to: target, in: folder) }
    let (other, _, edit) = try f.make(data)
    try Data(repeating: 18, count: data.count).write(to: other.file)
    #expect(throws: (any Error).self) { try edit.export(to: target, in: folder) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path) == ["Pending"])
  }

  @Test func finderRecoveryRequiresNonProvisionalVerifiedFailure() throws {
    let f = FailedFinderSave()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let (_, _, copy) = try f.make(Data())
    func event(_ stage: UploadEvent.Stage, verified: Bool = true, provisional: Bool = false)
      -> UploadEvent
    {
      UploadEvent(
        id: UUID(), path: f.name, stage: stage, provisional: provisional,
        localCopyVerified: verified, recovery: copy)
    }
    #expect(event(.failed("error")).recovery?.bytes == 0)
    #expect(event(.failed("error"), verified: false).recovery == nil)
    #expect(event(.failed("error"), provisional: true).recovery == nil)
    #expect(event(.refused("error")).recovery == nil)
    #expect(event(.confirmed).recovery == nil)
    var notices = FinderSaveWarnings()
    let now = ContinuousClock.now
    let first = notices.record(path: f.name, issue: "offline", recovery: copy, now: now)
    #expect(first)
    let row = try #require(notices.items.first)
    #expect(row.recovery?.bytes == 0)
    let repeated = notices.record(path: f.name, issue: "offline", now: now)
    #expect(!repeated)
    #expect(notices.items.first?.recovery == nil)
    let dismissed = notices.dismiss(row.id)
    #expect(!dismissed)
  }
#endif
