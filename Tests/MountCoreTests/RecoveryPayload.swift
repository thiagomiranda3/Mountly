import Foundation
import Testing

@testable import MountCore

@Test func independentReceiptDoesNotAuthorizeReplay() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  var p = Profile()
  p.kind = .s3
  p.readOnly = false
  let name = "draft.txt"
  let local = Data("unpublished".utf8)
  let journal = try Journal(
    profile: p, path: "Água/" + name, size: Int64(local.count), version: "", base: root)
  try local.write(to: journal.file)
  let partial = try RecoveryPayload(folder: journal.folder, profile: p.id)
  #expect(partial.name == nil)
  #expect(try await !partial.save(to: root.appending(path: "partial")))
  try journal.beginUpload(fileDigest(journal.file))
  let db = journal.folder.appending(path: "journal.sqlite")
  try Data([0]).write(to: db)
  #expect(throws: Failure.self) { try PendingUpload(folder: journal.folder) }
  #expect(throws: Failure.self) { try RecoveryPayload(folder: journal.folder, profile: UUID()) }
  let recovery = try RecoveryPayload(folder: journal.folder, profile: p.id)
  #expect(recovery.name == name)
  let export = root.appending(path: "saved")
  #expect(try await recovery.save(to: export))
  await #expect(throws: Failure.self) { try await recovery.save(to: export) }
  await #expect(throws: Failure.self) {
    try await recovery.save(to: journal.folder.appending(path: "nested"))
  }
  #expect(try Data(contentsOf: export) == local)
  #expect(try Data(contentsOf: db) == Data([0]))
  #expect(throws: Failure.self) { try journal.record("confirmed") }
  let second = try Journal(
    profile: p, path: name, size: Int64(local.count), version: "", base: root)
  try local.write(to: second.file)
  try fm.copyItem(
    at: journal.folder.appending(path: "payload.plist"),
    to: second.folder.appending(path: "payload.plist"))
  let copied = try RecoveryPayload(folder: second.folder, profile: p.id)
  #expect(copied.name == nil)
  #expect(try await !copied.save(to: root.appending(path: "relocated")))
  try Data("other bytes".utf8).write(to: journal.file)
  #expect(try await !recovery.save(to: root.appending(path: "mismatch")))
  let replacement = root.appending(path: "linked")
  try fm.moveItem(at: journal.file, to: replacement)
  try fm.createSymbolicLink(at: journal.file, withDestinationURL: replacement)
  await #expect(throws: Failure.self) {
    try await recovery.save(to: root.appending(path: "invalid"))
  }
  #expect(try Data(contentsOf: export) == local)
}

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_POWER_PHASE"] != nil))
  func recoveryPowerCut() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(filePath: try #require(env["MOUNTLY_POWER_ROOT"]))
    let disk = root.appending(path: "disk")
    var p = Profile()
    p.id = try #require(env["MOUNTLY_POWER_PROFILE"].flatMap(UUID.init(uuidString:)))
    p.kind = .s3
    p.name = "Offline test"
    p.readOnly = false
    p.bucket = "temporary-fixture"
    p.host = "127.0.0.1"
    p.user = "fixture"
    let catalog = root.appending(path: "map.json")
    let cases = ["complete", "missing", "torn", "cutoff", "replaced", "receipt", "before", "hot"]
    if env["MOUNTLY_POWER_PHASE"] == "stage" {
      var records = [String: String]()
      for name in cases {
        let source = try Data(contentsOf: root.appending(path: "local/" + name))
        let journal = try Journal(
          profile: p, path: name, size: Int64(source.count), version: "before", base: disk)
        try source.write(to: journal.file)
        records[name] = journal.folder.lastPathComponent
        if name != "before" { try journal.beginUpload(fileDigest(journal.file)) }
      }
      try JSONEncoder().encode(records).write(to: catalog, options: .withoutOverwriting)
      _exit(83)
    }
    let records = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: catalog))
    for name in cases {
      let key = try #require(records[name])
      let candidate = disk.appending(path: p.id.uuidString).appending(path: key)
      let recovered = try RecoveryPayload(folder: candidate, profile: p.id)
      let target = root.appending(path: "out/" + name)
      let result = try await recovered.save(to: target)
      #expect(result == !["cutoff", "replaced", "before", "receipt"].contains(name))
      let item = try? PendingUpload(folder: candidate)
      if name == "complete" {
        let item = try #require(item)
        #expect(try item.hasVerifiedPayload() && item.matches(p))
      } else if name == "before" {
        #expect(item?.state == "receiving" && item?.canRecover == false)
      } else if name == "cutoff" || name == "replaced" {
        let item = try #require(item)
        #expect(try !item.hasVerifiedPayload())
        let client = try Storage(Account(p))
        await #expect(throws: Failure.self) {
          try await item.recover(using: client, approved: client.currentSession)
        }
        #expect(await client.statistics().requests == 0)
      } else {
        #expect(item == nil)
      }
      #expect(
        try Data(contentsOf: target) == Data(contentsOf: candidate.appending(path: "upload.data")))
      print("Power model", name, "verified", result)
    }
  }
#endif
