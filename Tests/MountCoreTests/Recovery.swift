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
  if env["MOUNTLY_RECOVERY_CREATE"] == "yes" {
    let journal = try Journal(
      id: UUID(), path: "Files/Ficha.txt", size: 8000, version: "v1", base: root)
    let file = try FileHandle(forWritingTo: journal.file)
    try file.write(contentsOf: bytes)
    if tag != "receiving" {
      try file.synchronize()
      try file.close()
      try journal.record("uploading")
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
  let copy = root.appendingPathComponent("export")
  try record.export(to: copy)
  #expect(try Data(contentsOf: copy) == bytes)
}
@Test func capacityLimit() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  #expect(throws: Failure.self) {
    try Journal(id: UUID(), path: "x", size: Int64.max, version: "", base: root)
  }
}
