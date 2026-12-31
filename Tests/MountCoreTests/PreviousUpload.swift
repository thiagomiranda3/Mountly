import Foundation
import Testing

@testable import MountCore

@Test func previousVersionReceiptIsExclusiveAndBound() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  var p = Profile()
  p.name = "Receipt"
  p.kind = .ftp
  p.host = "127.0.0.1"
  p.allowPlain = true
  p.user = "example"
  p.readOnly = false
  if p.kind.usesFTP { p.exclusiveFTPWriter = true }
  func candidate() throws -> (Journal, WriteLocations, Data) {
    let job = try Journal(profile: p, path: "leaf.txt", size: 4, version: "", base: root)
    try Data("edit".utf8).write(to: job.file)
    let edit = try fileDigest(job.file)
    try job.beginUpload(edit)
    let names = try job.saveLocations(profile: p, path: "leaf.txt", replacing: true, content: edit)
    return (job, names, edit)
  }
  let (job, names, edit) = try candidate()
  let (other, _, _) = try candidate()
  let digest = Data(repeating: 47, count: 32)
  let file = PreviousReceipt.location(job.folder)
  let record = try PendingUpload(folder: job.folder)
  #expect(!record.canSavePrevious(using: p))
  for (key, length, hash) in [
    (UUID(), 0, digest), (names.transaction, -1, digest), (names.transaction, 0, Data()),
  ] {
    #expect(throws: Failure.self) {
      try job.recordPrevious(
        profile: p, transaction: key, edit: edit, size: Int64(length), digest: hash)
    }
  }
  try job.recordPrevious(
    profile: p, transaction: names.transaction, edit: edit, size: 0, digest: digest)
  let saved = try Data(contentsOf: file)
  #expect(throws: (any Error).self) {
    try job.recordPrevious(
      profile: p, transaction: names.transaction, edit: edit, size: 41, digest: edit)
  }
  #expect(try Data(contentsOf: file) == saved)
  #expect(record.canSavePrevious(using: p))
  var read = p
  read.readOnly = true
  #expect(record.canSavePrevious(using: read) && !record.matches(read))
  read.root = "another-target"
  #expect(!record.canSavePrevious(using: read))
  try fm.copyItem(at: file, to: PreviousReceipt.location(other.folder))
  #expect(try !PendingUpload(folder: other.folder).canSavePrevious(using: p))
  try Data("damaged".utf8).write(to: file)
  #expect(!record.canSavePrevious(using: p))
  #expect(record.locations?.backup == names.backup)
  #expect(try record.hasVerifiedPayload())
}

#if DEBUG
  func exercisePreviousVersion(
    _ pending: PendingUpload, account: Account, expected: Data, root: URL
  ) async throws {
    let fm = FileManager.default
    let names = try #require(pending.locations)
    let backup = try #require(names.backup)
    let directory = root.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    let dest = directory.appendingPathComponent("previous")
    let before = try Remote(account).list("")
    var p = account.profile
    p.readOnly = true
    let reader = try Storage(Account(p, secret: "test-only"))
    var remapped = p
    remapped.root += "-changed"
    let wrong = try Storage(Account(remapped, secret: "test-only"))
    await #expect(throws: Failure.self) {
      try await pending.savePrevious(using: wrong, to: dest, control: DownloadControl()) { _, _ in }
    }
    #expect(await wrong.statistics().requests == 0)
    let cancelled = DownloadControl()
    cancelled.cancel()
    await #expect(throws: CancellationError.self) {
      try await pending.savePrevious(using: reader, to: dest, control: cancelled) { _, _ in }
    }
    #expect(await reader.statistics().requests == 0)
    let contender = Data("outside".utf8)
    try contender.write(to: dest, options: .withoutOverwriting)
    await #expect(throws: Failure.self) {
      try await pending.savePrevious(using: reader, to: dest, control: DownloadControl()) { _, _ in
      }
    }
    #expect(await reader.statistics().requests == 0)
    #expect(try Data(contentsOf: dest) == contender)
    try fm.removeItem(at: dest)
    let receipt = PreviousReceipt.location(pending.id)
    let held = root.appendingPathComponent(UUID().uuidString)
    for reason in ["collision", "session", "cancel", "receipt"] {
      let control = DownloadControl()
      do {
        try await pending.savePrevious(using: reader, to: dest, control: control) { done, total in
          guard done == total else { return }
          do {
            switch reason {
            case "collision": try contender.write(to: dest, options: .withoutOverwriting)
            case "session": reader.resetSession()
            case "receipt": try FileManager.default.moveItem(at: receipt, to: held)
            default: control.cancel()
            }
          } catch { Issue.record(error) }
        }
        Issue.record("Published previous version during \(reason) on \(p.kind)")
      } catch is CancellationError { #expect(reason == "cancel") } catch {
        #expect(error is Failure)
      }
      if reason == "collision" {
        #expect(try Data(contentsOf: dest) == contender)
        try fm.removeItem(at: dest)
      }
      if reason == "receipt" { try fm.moveItem(at: held, to: receipt) }
      #expect(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
    // A damaged local edit must not make an independent original unavailable.
    let local = try Data(contentsOf: pending.file)
    try Data("broken".utf8).write(to: pending.file)
    try await pending.savePrevious(using: reader, to: dest, control: DownloadControl()) { _, _ in }
    #expect(try Data(contentsOf: dest) == expected)
    #expect(try Data(contentsOf: pending.file) == Data("broken".utf8))
    try local.write(to: pending.file)
    try fm.removeItem(at: dest)
    #expect(try PendingUpload(folder: pending.id) == pending)
    let after = try Remote(account).list("")
    #expect(before.count == after.count && before.allSatisfy { after.contains($0) })
    let replaced = root.appendingPathComponent(UUID().uuidString)
    for data in [Data(repeating: 90, count: expected.count), Data("longer than before".utf8)] {
      try data.write(to: replaced)
      try Remote(account).call(account.profile.url(backup), upload: replaced)
      await #expect(throws: Failure.self) {
        try await pending.savePrevious(using: reader, to: dest, control: DownloadControl()) {
          _, _ in
        }
      }
      #expect(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
      #expect(try pending.hasVerifiedPayload())
    }
    print(
      "PASS verified original rescue, wrong profile, cancellation, collision, reset and changed backup",
      p.kind)
  }
#endif
