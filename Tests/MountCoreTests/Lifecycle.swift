import Foundation
import Testing

@testable import MountCore

/// Run by scripts/lifecycle.py in isolated processes, including a build
/// from the last 0.7.0 commit. Only synthetic loopback profiles are used.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LIFECYCLE"] != nil))
func diskLifecycle() async throws {
  let env = ProcessInfo.processInfo.environment
  let stage = try #require(env["MOUNTLY_LIFECYCLE"])
  let base = URL(fileURLWithPath: try #require(env["MOUNTLY_LIFECYCLE_ROOT"]))
    .resolvingSymlinksInPath()
  var p = Profile()
  p.id = try #require(UUID(uuidString: env["MOUNTLY_LIFECYCLE_ID"] ?? ""))
  p.name = "Fixture-" + String(p.id.uuidString.prefix(10))
  p.host = "127.0.0.1"
  p.user = "fixture"
  p.port = try #require(Int(env["MOUNTLY_BENCH_SFTP"] ?? ""))
  p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
  p.readOnly = false
  p.localEdits = true
  let client = try Storage(Account(p, secret: "fixture-only"))
  let disks = base.appendingPathComponent("disks")
  let journals = base.appendingPathComponent("pending")
  let fm = FileManager.default
  if stage == "orphan" {
    await #expect(throws: Failure.self) {
      try await Bridge.editing(client, base: disks, journals: journals)
    }
    return
  }
  let bridge = try await Bridge.editing(client, base: disks, journals: journals)
  let session = try #require(bridge.edits)
  let point = try await Mount.attach(bridge, base: base.appendingPathComponent("mnt"))
  let draft = point.appendingPathComponent("Draft.txt")
  let file = point.appendingPathComponent("Hello.txt")
  let text = Data("saved from 0.7".utf8)
  let note = Data("unpublished note".utf8)
  do {
    if stage == "create" {
      try text.write(to: file, options: .atomic)
      let change = try #require(try await session.review(only: "Hello.txt").first)
      try await session.publish(change)
      try note.write(to: draft)
      try await session.prepareOffline(control: DownloadControl()) { _, _ in }
      #if LEGACY_DISK
      let log = try Journal(
        id: p.id, path: "draft.txt", size: Int64(note.count), version: "", base: journals)
      #else
      let log = try Journal(
        profile: p, path: "draft.txt", size: Int64(note.count), version: "", base: journals)
      #endif
      try note.write(to: log.file)
      try log.record("unconfirmed")
    } else {
      #expect(try Data(contentsOf: file) == text)
      #expect(try Data(contentsOf: draft) == note)
      let entries = try fm.contentsOfDirectory(
        at: journals.appendingPathComponent(p.id.uuidString), includingPropertiesForKeys: nil)
      let log = try PendingUpload(folder: #require(entries.first))
      #expect(log.state == "unconfirmed")
      #expect(try Data(contentsOf: log.file) == note)
      #if !LEGACY_DISK
        #expect(!log.canRecover)
        let new = point.appendingPathComponent("New.txt")
        if stage == "migrate" {
          let plan = try await session.compareServer()
          let first = try #require(plan.first { $0.path == "New.txt" })
          try await session.resolve(first, as: .receive)
          #expect(try Data(contentsOf: new) == Data("from server".utf8))
        }
        if stage == "crash" {
          let bytes = Data("survive abrupt exit".utf8)
          let extra = point.appendingPathComponent("Crash.txt")
          try bytes.write(to: extra)
          let f = try FileHandle(forWritingTo: extra)
          try f.synchronize()
          try f.close()
          try session.drafts.register(["Crash.txt"])
          try Data(point.path.utf8).write(to: base.appendingPathComponent("active"))
          Darwin._exit(87)
        }
        if stage == "reopen" {
          #expect(try Data(contentsOf: new) == Data("from server".utf8))
          #expect(
            try Data(contentsOf: point.appendingPathComponent("Crash.txt"))
              == Data("survive abrupt exit".utf8))
          #expect(session.drafts.paths["Crash.txt"] != nil)
        }
      #endif
    }
    print("Lifecycle", stage, "passed")
  } catch { Issue.record(error) }
  #if LEGACY_DISK
    // The fixture is also compiled against the 0.7 checkout.
    try await Mount.ejectImage(point)
  #else
    try await Mount.ejectImage(point, owner: bridge)
  #endif
  bridge.stop()
  rmdir(point.path)
}

#if !LEGACY_DISK
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TINY_VOLUME"] != nil))
  func tinyVolume() async throws {
    let env = ProcessInfo.processInfo.environment
    let disk = URL(fileURLWithPath: try #require(env["MOUNTLY_TINY_VOLUME"]))
    let free = try #require(
      try disk.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity)
    #expect(free < 64 << 20)
    #expect(throws: Failure.self) {
      try EditSession.requireFreeSpace(Int64(free), incoming: 1, backup: 4096)
    }
    let profile = Profile()
    #expect(throws: Failure.self) {
      try Journal(profile: profile, path: "test", size: 1024, version: "", base: disk)
    }
    let remaining = try FileManager.default.contentsOfDirectory(
      atPath: disk.appendingPathComponent(profile.id.uuidString).path)
    #expect(remaining.isEmpty)
    var demo = Profile()
    demo.name = "Capacity"
    demo.kind = .demo
    let storage = try Storage(Account(demo))
    let root = disk.appendingPathComponent(profile.id.uuidString)
    do {
      try await storage.download(
        "Exemplos/100 GiB.bin", to: root.appendingPathComponent("copy"),
        control: DownloadControl(), verifiedCopy: true
      ) { _, _ in Issue.record("Started a transfer that cannot fit") }
      Issue.record("Accepted a download exceeding free space")
    } catch let failure as Failure {
      #expect(failure.status == 507)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }
#endif
