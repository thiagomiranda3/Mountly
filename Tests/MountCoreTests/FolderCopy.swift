import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BATCH_LAB"] != nil))
func folderRestart() async throws {
  let env = ProcessInfo.processInfo.environment
  let base = URL(filePath: try #require(env["MOUNTLY_BATCH_LAB"]), directoryHint: .isDirectory)
  let name = "Batch"
  var p = Profile()
  p.name = name
  p.kind = .dav
  p.id = try #require(UUID(uuidString: env["MOUNTLY_BATCH_ID"] ?? ""))
  p.host = "127.0.0.1"
  p.port = try #require(Int(env["MOUNTLY_BATCH_PORT"] ?? ""))
  p.allowPlain = true
  p.ttl = 300
  let storage = try Storage(Account(p))
  let dest = base.appendingPathComponent("Recovered")
  let action = env["MOUNTLY_BATCH_ACTION"]
  if action == "reject" {
    await #expect(throws: Failure.self) {
      try await storage.downloadFolder(name, to: dest, control: DownloadControl()) { _, _ in }
    }
    #expect(!FileManager.default.fileExists(atPath: dest.path))
    return
  }
  try await storage.downloadFolder(name, to: dest, control: DownloadControl()) { done, _ in
    if action == "stop", done == 8000 * 8 {
      print("INTERRUPT after 8000")
      fflush(nil)
      Darwin._exit(71)
    }
  }
  #expect(action == "resume")
}

func verifyFolderCopy(_ account: Account) async throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let dest = dir.appendingPathComponent("download")
  let client = try Storage(account)
  let control = DownloadControl()
  await #expect(throws: CancellationError.self) {
    try await client.downloadFolder("Batch", to: dest, control: control) { done, total in
      if done > 0 && done < total { control.cancel() }
    }
  }
  let staged = FolderCopy.staging(dest).appendingPathComponent("contents/file")
  #expect(!fm.fileExists(atPath: dest.path))
  #expect(try Data(contentsOf: staged) == Data("first".utf8))
  var other = account
  other.profile.id = UUID()
  let foreign = try Storage(other)
  await #expect(throws: Failure.self) {
    try await foreign.downloadFolder("Batch", to: dest, control: DownloadControl()) { _, _ in }
  }
  #expect(await foreign.statistics().bytes == 0)
  try await Storage(account).downloadFolder("Batch", to: dest, control: DownloadControl()) { _, _ in
  }
  #expect(try Data(contentsOf: dest.appendingPathComponent("file")) == Data("first".utf8))
  #expect(try Data(contentsOf: dest.appendingPathComponent("zero")).isEmpty)
  #expect(try Data(contentsOf: dest.appendingPathComponent("nested/café")) == Data("second".utf8))
  #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["download"])

  try await verifyComparison(client, folder: dest)
  let picked = dir.appendingPathComponent("selection")
  let chosen = ["nested": true, "file": false]
  let partial = DownloadControl()
  await #expect(throws: CancellationError.self) {
    try await client.downloadFolder("Batch", to: picked, control: partial, selection: chosen) {
      done, total in
      if done > 0 && done < total { partial.cancel() }
    }
  }
  #expect(!fm.fileExists(atPath: picked.path))
  for selection in [
    ["file": false, "zero": false], ["file": false, "nested": false],
    ["missing": true], ["../other": false], [:],
  ] {
    await #expect(throws: Failure.self) {
      try await client.downloadFolder(
        "Batch", to: picked, control: DownloadControl(), selection: selection
      ) { _, _ in }
    }
    #expect(!fm.fileExists(atPath: picked.path))
  }
  try await Storage(account).downloadFolder(
    "Batch", to: picked, control: DownloadControl(), selection: chosen
  ) { _, _ in }
  #expect(try Set(fm.contentsOfDirectory(atPath: picked.path)) == ["file", "nested"])
  #expect(try Data(contentsOf: picked.appendingPathComponent("file")) == Data("first".utf8))
  #expect(try Data(contentsOf: picked.appendingPathComponent("nested/café")) == Data("second".utf8))
  print(
    "PASS selected files and folders, cancellation, resume and changed set", account.profile.kind)
  let conflict = dir.appendingPathComponent("other")
  await #expect(throws: Failure.self) {
    try await client.downloadFolder("Batch", to: conflict, control: DownloadControl()) {
      done, total in
      if done == total { try? Data("other".utf8).write(to: conflict, options: .withoutOverwriting) }
    }
  }
  #expect(try Data(contentsOf: conflict) == Data("other".utf8))
  print("PASS folder resume, account mismatch and exclusive destination", account.profile.kind)
}

@Test func batchOwnershipAndConflicts() throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let dest = dir.appendingPathComponent("Folder")
  var plan = FolderSnapshot()
  plan.identity = Data(repeating: 1, count: 32)
  plan.directories.append("nested")
  let original = try FolderCopy(dest, plan: plan)
  #expect(throws: Failure.self) { try FolderCopy(dest, plan: plan) }
  let old = dir.appendingPathComponent("previous")
  try fm.moveItem(at: original.tree, to: old)
  try fm.createDirectory(at: original.tree, withIntermediateDirectories: false)
  #expect(throws: Failure.self) { try original.publish(dest) }
  #expect(fm.fileExists(atPath: old.appendingPathComponent("nested").path))
  #expect(!fm.fileExists(atPath: dest.path))

  let second = dir.appendingPathComponent("Second")
  try fm.createSymbolicLink(at: FolderCopy.staging(second), withDestinationURL: old)
  #expect(throws: Failure.self) { try FolderCopy(second, plan: plan) }
  #expect(try fm.contentsOfDirectory(atPath: old.path) == ["nested"])
}

@Test func selectedRootItems() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Demo"
  let storage = try Storage(Account(p))
  let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dest) }
  await #expect(throws: Failure.self) {
    try await storage.downloadFolder("", to: dest, control: DownloadControl()) { _, _ in }
  }
  try await storage.downloadFolder(
    "", to: dest, control: DownloadControl(),
    selection: ["Leia-me.txt": false]
  ) { _, _ in }
  #expect(try FileManager.default.contentsOfDirectory(atPath: dest.path) == ["Leia-me.txt"])
  #expect(try Data(contentsOf: dest.appendingPathComponent("Leia-me.txt")) == Demo.hello)
}
