#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  private let crashEnvironment = ProcessInfo.processInfo.environment

  /// The Python fixture owns the origin and input, and checks every byte
  /// independently. Exit without defers so open handles and claims are real.
  @Test(.enabled(if: crashEnvironment["MOUNTLY_CRASH_DIR"] != nil))
  func crashWrite() async throws {
    let env = crashEnvironment
    let folder = URL(fileURLWithPath: try #require(env["MOUNTLY_CRASH_DIR"]))
    let stop = try #require(env["MOUNTLY_CRASH_POINT"])
    let kind = try #require(Provider(rawValue: env["MOUNTLY_CRASH_KIND"] ?? ""))
    let kinds = fixtureProviders
    let index = try #require(kinds.firstIndex(of: kind))
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",")
    try #require(ports.count == kinds.count)
    var p = Profile()
    p.kind = kind
    p.name = "Crash-" + kind.rawValue
    p.host = "127.0.0.1"
    p.port = try #require(Int(ports[index]))
    p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
    p.user = "fixture"
    p.readOnly = false
    p.allowPlain = true
    p.root = "Crash-" + kind.rawValue + "-" + stop
    if kind == .s3 { p.bucket = "mountly-crash" }
    p.id = try #require(UUID(uuidString: env["MOUNTLY_CRASH_ID"] ?? ""))
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    let input = try Data(contentsOf: folder.appendingPathComponent("input"))
    let path = "shared.txt"
    let base = folder.appendingPathComponent("journal")
    if let state = env["MOUNTLY_REOPEN_STATE"] {
      let fm = FileManager.default
      let dir = base.appendingPathComponent(p.id.uuidString)
      if state == "absent" {
        if fm.fileExists(atPath: dir.path) {
          #expect(try fm.contentsOfDirectory(atPath: dir.path).isEmpty)
        }
        return
      }
      let entries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
      try #require(entries.count == 1)
      let record = try PendingUpload(folder: entries[0])
      try #require(record.state == state && record.path == path)
      #expect(record.matches(p) == (state == "uploading"))
      #expect(try record.hasVerifiedPayload() == (state == "uploading"))
      if let action = env["MOUNTLY_CLAIM_CHECK"] {
        let client = try Storage(Account(p, secret: "test-only"))
        if action == "held" {
          await #expect(throws: Failure.self) { try await client.reviewClaim(record) }
          #expect(await client.statistics().requests == 0)
        } else {
          let review = try await client.reviewClaim(record)
          try await client.releaseClaim(review)
          #expect(try PendingUpload(folder: record.id) == record)
          #expect(try record.hasVerifiedPayload())
        }
        return
      }
      if kind != .s3 && !["receiving", "durable", "uploading"].contains(stop) {
        let names = try #require(record.locations)
        #expect(names.path == path)
        let backup = try #require(names.backup)
        #expect((names.reservation != nil) == kind.usesRename)
        let locations = [backup, names.temporary, names.reservation ?? ""]
        try JSONEncoder().encode(locations).write(to: folder.appendingPathComponent("locations"))
      } else {
        #expect(record.locations == nil)
      }
      let startedRename =
        kind != .s3 && ["moving", "moved", "publishing", "published", "verifying", "verified"].contains(stop)
      #expect(record.canSavePrevious(using: p) == startedRename)
      if startedRename {
        // Reopen with writes disabled. The record identifies the account
        // independently of how it is mounted in this new process.
        p.readOnly = true
        let client = try Storage(Account(p, secret: "test-only"))
        let previous = folder.appendingPathComponent("previous-version")
        if stop == "moving" {
          await #expect(throws: Failure.self) {
            try await record.savePrevious(
              using: client, to: previous, control: DownloadControl()) { _, _ in }
          }
          #expect(!fm.fileExists(atPath: previous.path))
        } else {
          try await record.savePrevious(
            using: client, to: previous, control: DownloadControl()) { _, _ in }
          #expect(try PendingUpload(folder: record.id) == record)
          #expect(try record.hasVerifiedPayload())
        }
      }
      let dest = folder.appendingPathComponent("export")
      try record.export(to: dest)
      #expect(try Data(contentsOf: dest) == (stop == "receiving" ? Data() : input))
      return
    }

    let client = try Storage(Account(p, secret: "test-only"))
    let checkpoint: @Sendable (String) -> Void = { stage in
      guard stage == stop else { return }
      do {
        if let python = env["MOUNTLY_CLAIM_PYTHON"], let script = env["MOUNTLY_CLAIM_WATCH"] {
          let child = Process()
          child.executableURL = URL(fileURLWithPath: python)
          child.arguments = [script, String(getpid()), folder.appendingPathComponent("stopped").path,
                             folder.appendingPathComponent("resume").path]
          child.environment = env.merging(["MOUNTLY_PEER": "A"]) { _, new in new }
          let done = DispatchSemaphore(value: 0)
          child.terminationHandler = { _ in done.signal() }
          try child.run()
          guard done.wait(timeout: .now() + 30) == .success, child.terminationStatus == 0 else {
            _exit(75)
          }
        }
        try Data(stage.utf8).write(
          to: folder.appendingPathComponent("reached"), options: .withoutOverwriting)
        _exit(73)
      } catch { _exit(74) }
    }
    try await client.observeWriteStages(checkpoint)
    try await client.interceptPublication { _ in checkpoint("publishing") }
    let previous = try await client.stat(path)
    checkpoint("before")
    let journal = try Journal(
      profile: p, path: path, size: Int64(input.count), version: previous.etag, base: base)
    checkpoint("receiving")
    let file = try FileHandle(forWritingTo: journal.file)
    try file.write(contentsOf: input)
    try file.synchronize()
    try file.close()
    checkpoint("durable")
    let digest = try fileDigest(journal.file)
    try journal.beginUpload(digest)
    checkpoint("uploading")
    try await client.apply(
      .put(journal.file, previous), to: path, expected: digest, journal: journal)
    checkpoint("verified")
    if stop == "confirmed" {
      try journal.record("confirmed")
      checkpoint("confirmed")
    }
    try journal.confirmed()
    checkpoint("cleaned")
    Issue.record("Missing interruption")
  }
#endif
