import Foundation
import Testing

@testable import MountCore

/// This test runs only in a separate SwiftPM process launched by recovery.sh.
/// It exits before clean-up and reopens the same journal in a second process.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RECOVERY_ROOT"] != nil))
func recoveryProcess() throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_RECOVERY_ROOT"]))
  let tag = try #require(env["MOUNTLY_RECOVERY_PHASE"])
  guard ["receiving", "uploading", "unconfirmed", "conflict", "confirmed"].contains(tag) else {
    throw Failure("Bad phase")
  }
  let marker = root.appendingPathComponent("pending")
  let bytes = Data(repeating: 0x42, count: tag == "receiving" ? 4000 : 8000)
  var profile = Profile()
  profile.id = try #require(UUID(uuidString: "E97F5067-2A9A-43D0-A6F9-E9A14D2D54B2"))
  profile.kind = .s3
  profile.bucket = "test-bucket"
  profile.readOnly = false
  profile.root = "A"
  if env["MOUNTLY_RECOVERY_CREATE"] == "yes" {
    let journal = try Journal(
      profile: profile, path: "Files/Ficha.txt", size: 8000, version: "v1", base: root)
    let file = try FileHandle(forWritingTo: journal.file)
    try file.write(contentsOf: bytes)
    if tag != "receiving" {
      try file.synchronize()
      try file.close()
      try journal.beginUpload(fileDigest(journal.file))
      if tag != "uploading" { try journal.record(tag) }
    }
    try Data(journal.folder.path.utf8).write(to: marker, options: .withoutOverwriting)
    Darwin._exit(86)
  }
  let folder = URL(filePath: try String(contentsOf: marker, encoding: .utf8))
  let record = try PendingUpload(folder: folder)
  #expect(record.path == "Files/Ficha.txt")
  #expect(record.state == tag)
  #expect(record.canRecover == (tag != "receiving" && tag != "confirmed"))
  #expect(record.matches(profile) == record.canRecover)
  profile.root = "B"
  #expect(!record.matches(profile))
  let copy = root.appendingPathComponent("export")
  try record.export(to: copy)
  #expect(try Data(contentsOf: copy) == bytes)
}
@Test func capacityLimit() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  #expect(throws: Failure.self) {
    try Journal(profile: Profile(), path: "x", size: Int64.max, version: "", base: root)
  }
}

@Test func pendingDestinationAndIntegrity() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  var p = Profile()
  p.kind = .s3
  p.bucket = "test-bucket"
  p.host = "127.0.0.1"
  p.name = "Fixture"
  p.user = "fixture"
  p.port = 443
  p.root = "Ação"
  p.readOnly = false
  let journal = try Journal(profile: p, path: "a/b.txt", size: 4, version: "old", base: root)
  try Data("copy".utf8).write(to: journal.file)
  try journal.beginUpload(fileDigest(journal.file))
  try journal.record("unconfirmed")
  let record = try PendingUpload(folder: journal.folder)
  p.name = "Renamed"
  p.ttl = 45
  #expect(record.matches(p))
  for change: (inout Profile) -> Void in [
    { $0.kind = .dav }, { $0.host = "localhost" }, { $0.port += 1 }, { $0.user += "2" },
    { $0.bucket += "-b" }, { $0.region = "us-east-2" }, { $0.root += "/B" },
    { $0.root = $0.root.decomposedStringWithCanonicalMapping },
    { $0.id = UUID() }, { $0.allowPlain = true }, { $0.readOnly = true },
  ] {
    var other = p
    change(&other)
    #expect(!record.matches(other))
  }
  let storage = try Storage(Account(p, secret: "test-only"))
  for value in ["Copy", "cop", ""] {
    let bytes = Data(value.utf8)
    try bytes.write(to: journal.file)
    await #expect(throws: Failure.self) { try await record.recover(using: storage) }
    let destination = root.appendingPathComponent(UUID().uuidString)
    try record.export(to: destination)
    #expect(try Data(contentsOf: destination) == bytes)
  }
  try Data("copy".utf8).write(to: journal.file)
  try journal.record("confirmed")
  await #expect(throws: Failure.self) { try await record.recover(using: storage) }
  #expect(await storage.statistics().requests == 0)
}
