import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DAV_WRITE_LAB"] != nil))
func davWriteProofAndTraffic() async throws {
  let env = ProcessInfo.processInfo.environment
  let size = try #require(env["MOUNTLY_DAV_WRITE_SIZE"].flatMap(Int.init))
  try #require(size == (4 << 20) - 127 || size == (12 << 20) + 131)
  var profile = Profile()
  profile.name = "Write " + String(profile.id.uuidString.prefix(6))
  profile.kind = .dav
  profile.host = "127.0.0.1"
  profile.port = try #require(env["MOUNTLY_DAV_WRITE_LAB"].flatMap(Int.init))
  profile.allowPlain = true
  profile.user = "fixture"
  profile.readOnly = false
  profile.localEdits = true
  profile.hideLocalDisk = true
  let fm = FileManager.default
  let root = URL(fileURLWithPath: try #require(env["MOUNTLY_DAV_WRITE_ROOT"]), isDirectory: true)
  let storage = try Storage(Account(profile, secret: "test-only"))
  let logs = root.appendingPathComponent("pending")
  let bridge = try await Bridge.editing(
    storage, base: root.appendingPathComponent("client"), journals: logs)
  defer { bridge.stop() }
  let edits = try #require(bridge.edits)
  let disk = try await Mount.attach(bridge)
  do {
    try await edits.prepareOffline(control: DownloadControl()) { _, _ in }
    let name = "Proof.bin"
    let url = disk.appendingPathComponent(name)
    let phase = root.appendingPathComponent("phase")
    for (i, step) in ["replace", "again", "changed"].enumerated() {
      let next = Data(repeating: UInt8(66 + i), count: size)
      try next.write(to: url)
      let change = try #require(try await edits.review(compareContent: true).first)
      let prior = try #require(change.previous)
      try #require(prior.versioned)
      try Data(step.utf8).write(to: phase, options: .atomic)
      let start = ContinuousClock.now
      if step == "changed" {
        await #expect(throws: Failure.self) { try await edits.publish(change) }
        let dir = logs.appendingPathComponent(profile.id.uuidString)
        let items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let pending = try PendingUpload(folder: #require(items.first))
        #expect(pending.state == "conflict")
        #expect(try Data(contentsOf: pending.file) == next)
        #expect(try Data(contentsOf: url) == next)
        #expect(try await edits.review(compareContent: true).count == 1)
      } else {
        try await edits.publish(change)
        #expect(try await edits.review(compareContent: true).isEmpty)
      }
      print("DAV publication \(step) duration=\(start.duration(to: .now))")
      try fm.removeItem(at: phase)
    }
    let report = try await edits.compareServer()
    let conflict = try #require(report.first { $0.path == name })
    #expect(conflict.difference == .conflict)
    try await edits.verifyRemote(conflict)
    try Data("stale".utf8).write(to: phase, options: .withoutOverwriting)
    await #expect(throws: Failure.self) { try await edits.resolve(conflict, as: .send) }
    try fm.removeItem(at: phase)
    print("PASS WebDAV full comparison, changed again after review")
  } catch { Issue.record(error) }
  try await Mount.ejectImage(disk, owner: bridge)
  try await edits.sealAfterEjection(disk)
  rmdir(disk.path)
  profile.localEdits = false
  profile.id = UUID()
  try await networkDavWrite(profile, root: root, size: size)
}

private func networkDavWrite(_ profile: Profile, root: URL, size: Int) async throws {
  let phase = root.appendingPathComponent("phase")
  let logs = root.appendingPathComponent("network-pending")
  let storage = try Storage(Account(profile, secret: "test-only"))
  let bridge = try Bridge(storage, journalRoot: logs) { event in
    if case .receiving = event.stage, event.path == "Proof.bin" {
      try? Data("network".utf8).write(to: phase, options: .withoutOverwriting)
    }
  }
  defer { bridge.stop() }
  let disk = try await Mount.attach(bridge)
  do {
    let file = disk.appendingPathComponent("Proof.bin")
    let writer = try FileHandle(forUpdating: file)
    try writer.seek(toOffset: 3)
    try writer.write(contentsOf: Data([72]))
    do {
      try writer.synchronize()
      try writer.close()
    } catch { try? writer.close() }
    let folder = logs.appendingPathComponent(profile.id.uuidString)
    let items = try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: nil)
    let pending = try PendingUpload(folder: #require(items.first))
    #expect(pending.state == "conflict")
    let bytes = try Data(contentsOf: pending.file)
    try #require(bytes.count == size)
    #expect(bytes[3] == 72)
    print("PASS Finder network write stopped after remote change during receipt")
  } catch { Issue.record(error) }
  try await Mount.detach(disk)
  rmdir(disk.path)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DAV_BACKUP_LAB"] != nil))
func davMovedBackupLookup() async throws {
  let env = ProcessInfo.processInfo.environment
  let port = try #require(env["MOUNTLY_DAV_BACKUP_LAB"].flatMap(Int.init))
  let logs = URL(fileURLWithPath: try #require(env["MOUNTLY_DAV_BACKUP_ROOT"]), isDirectory: true)
  let cases = try #require(env["MOUNTLY_DAV_BACKUP_CASES"]).split(separator: ",")
  try #require(!cases.isEmpty)
  let path = "Café & 50%.bin"
  let mine = Data("my-edit!".utf8)
  for scenario in cases {
    var profile = Profile()
    profile.kind = .dav
    profile.host = "127.0.0.1"
    profile.port = port
    profile.user = "fixture"
    profile.allowPlain = true
    profile.readOnly = false
    profile.name = "DAV backup"
    profile.root = String(scenario) + "/Dados + 100%"
    let storage = try Storage(Account(profile, secret: "test-only"))
    let prior = try await storage.stat(path)
    try #require(prior.versioned && prior.size == 8)
    let journal = try Journal(
      profile: profile, path: path, size: Int64(mine.count), version: prior.etag, base: logs)
    try mine.write(to: journal.file)
    let proof = try fileDigest(journal.file)
    try journal.beginUpload(proof)
    let success = ["normal", "405", "501"].contains(String(scenario))
    do {
      try await storage.apply(
        .put(journal.file, prior), to: path, expected: proof, journal: journal)
      #expect(success, "Unexpected publication for \(scenario)")
    } catch {
      if success { throw error }
      try journal.record("unconfirmed")
      let pending = try PendingUpload(folder: journal.folder)
      #expect(try pending.hasVerifiedPayload())
      #expect(try Data(contentsOf: pending.file) == mine)
      #expect(pending.locations?.backup != nil)
    }
  }
  print("PASS DAV backup publication and local recovery", cases.count)
}
