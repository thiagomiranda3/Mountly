import CryptoKit
import Foundation
import Testing

@testable import MountCore

#if DEBUG
  struct ContainerPeer: Sendable {
    let base: URL
    let profile: Profile
    let scenario: String
    let length = 262_147

    init(_ env: [String: String], kind: Provider, scenario: String) throws {
      let folder = URL(
        filePath: try #require(env["MOUNTLY_DOCKER_PEER"]), directoryHint: .isDirectory)
      try #require(folder.lastPathComponent.hasPrefix("mountly-alpine-"))
      let token = try #require(env["MOUNTLY_DOCKER_PREFIX"])
      try #require(UUID(uuidString: token) != nil)
      base = folder
      self.scenario = scenario
      var p = Profile()
      p.kind = kind
      p.name = "Mountly lab"
      p.host = "127.0.0.1"
      p.port = try #require(env["MOUNTLY_DOCKER_PORT"].flatMap(Int.init))
      try #require((1024...65535).contains(p.port))
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.root = token
      if kind == .s3 { p.bucket = "mountly-test" }
      if kind == .sftp { p.known = try #require(env["MOUNTLY_TEST_HOSTS"]) }
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      profile = p
    }

    var path: String { scenario + ".bin" }
    var local: Data {
      let marker = Data("MOUNTLY-TEST-\(scenario)\n".utf8)
      return marker + Data(repeating: 77, count: length - marker.count)
    }
    var conflict: Bool { ["create", "replace", "stale", "sleep"].contains(scenario) }
    var successful: Bool { ["single", "update"].contains(scenario) }
    var other: Data { Data(repeating: 76, count: length) }
    var original: Data { Data(repeating: 65, count: length) }

    func client() throws -> Storage {
      try Storage(Account(profile, secret: "test-only"))
    }

    /// Stop at the publication barrier. In the sleep scenario only
    /// the spawned test process is suspended, never the user's Mac.
    func requestPeer(_ target: String) throws {
      guard target == path else { throw Failure("Unexpected publication path") }
      try waitForPeer(scenario)
    }

    func waitForPeer(_ operation: String) throws {
      guard
        operation == scenario
          || (scenario == "document"
            && ["Atomic.txt", "Report.txt", "Auto", "Save", "Export", "SaveAs"].contains(operation))
      else { throw Failure("Unexpected peer operation") }
      let signal = base.appendingPathComponent(operation + ".ready")
      let ack = base.appendingPathComponent(operation + ".done")
      if scenario == "sleep" {
        let child = Process()
        let env = ProcessInfo.processInfo.environment
        child.executableURL = URL(filePath: try #require(env["MOUNTLY_DOCKER_PYTHON"]))
        child.environment = ["MOUNTLY_PEER": "A", "PATH": "/usr/bin:/bin"]
        child.arguments = [
          try #require(env["MOUNTLY_DOCKER_PAUSE"]), String(getpid()), signal.path, ack.path,
        ]
        try child.run()
        child.waitUntilExit()
        guard child.terminationStatus == 0 else { throw Failure("Suspension watchdog failed") }
        return
      }
      try Data().write(to: signal, options: .withoutOverwriting)
      let end = ContinuousClock.now.advanced(by: .seconds(35))
      while !FileManager.default.fileExists(atPath: ack.path) {
        guard ContinuousClock.now < end else { throw Failure("Linux peer did not finish") }
        Thread.sleep(forTimeInterval: 0.01)
      }
      if scenario == "document", try Data(contentsOf: ack) != Data("peer-value".utf8) {
        throw Failure("Missing the independent writer's confirmation")
      }
    }

    /// Observe the server's actual conflict semantics after the very
    /// last listing. Keep this characterization separate from assertions
    /// about an earlier, detectable conflict.
    func latePublication() async throws {
      let mac = try client()
      // Unmodified FTP servers cannot pause RNTO on demand. Stop here,
      // after the last LIST and immediately before sending RNFR/RNTO.
      if ProcessInfo.processInfo.environment["MOUNTLY_DOCKER_CLIENT_BARRIER"] == "1" {
        try #require(profile.kind.usesFTP)
        try await mac.interceptFTPCommand { destination in
          if destination == path { try requestPeer(destination) }
        }
      }
      let update = scenario == "late-update"
      let prior = update ? try await mac.stat(path) : nil
      let journal = try Journal(
        profile: profile, path: path, size: Int64(length),
        version: prior?.etag ?? "", base: base.appendingPathComponent("late-journals"))
      try local.write(to: journal.file)
      let proof = try fileDigest(journal.file)
      try journal.beginUpload(proof)
      var published = false
      do {
        try await mac.apply(
          .put(journal.file, prior), to: path, expected: proof,
          baseline: update ? Data(SHA256.hash(data: original)) : nil, journal: journal)
        published = true
      } catch let error as Failure {
        try journal.recordFailure(error)
        let saved = try PendingUpload(folder: journal.folder)
        try #require(try saved.hasVerifiedPayload())
        try recover(saved)
      }
      let fresh = try client()
      let entry = try await fresh.stat(path)
      try #require(entry.size == length)
      let bytes = try await fresh.read(path, entry: entry, at: 0, count: length)
      let intact = bytes == other
      try #require(intact || bytes == local)
      try #require(published != intact)
      if update, profile.kind != .s3 {
        let backup = try #require(PendingUpload(folder: journal.folder).locations?.backup)
        let saved = try await fresh.stat(backup)
        let copy = try await fresh.read(backup, entry: saved, at: 0, count: length)
        try #require(copy == original)
      }
      if published { try journal.confirmed() }
      print("OBSERVED", profile.kind.rawValue, scenario, "peer-preserved=\(intact)")
    }

    func recover(_ record: PendingUpload) throws {
      try #require(record.path == path && record.canRecover)
      let destination = base.appendingPathComponent(path)
      try #require(try record.export(to: destination))
      let recovered = try Data(contentsOf: destination)
      try #require(recovered == local)
      try #require(try record.hasVerifiedPayload())
    }

    func run() async throws {
      let mac = try client()
      let update = ["update", "replace", "stale", "short", "drop"].contains(scenario)
      let prior = update ? try await mac.stat(path) : nil
      if let prior {
        let old = try await mac.read(path, entry: prior, at: 0, count: length)
        try #require(old == original)
      }
      let journal = try Journal(
        profile: profile, path: path, size: Int64(length), version: prior?.etag ?? "",
        base: base.appendingPathComponent("pending"))
      try local.write(to: journal.file)
      let digest = try fileDigest(journal.file)
      try journal.beginUpload(digest)
      if scenario == "stale" {
        try requestPeer(path)
      } else if conflict {
        try await mac.interceptPublication { try requestPeer($0) }
      }
      do {
        try await mac.apply(
          .put(journal.file, prior), to: path, expected: digest,
          baseline: update ? Data(SHA256.hash(data: original)) : nil, journal: journal)
        try #require(successful, "Unexpected publication after a competing write or failure")
        try journal.confirmed()
      } catch {
        try journal.recordFailure(error)
        if successful || !(error is Failure) { throw error }
        let saved = try PendingUpload(folder: journal.folder)
        try #require(try saved.hasVerifiedPayload() && saved.canRecover)
        let bytes = try Data(contentsOf: saved.file)
        try #require(bytes == local)
        if scenario == "replace", profile.kind != .s3 {
          let backup = try #require(saved.locations?.backup)
          let fresh = try client()
          let backupItem = try await fresh.stat(backup)
          let old = try await fresh.read(backup, entry: backupItem, at: 0, count: length)
          try #require(old == original)
        }
      }
      // A new client excludes Mountly's own metadata and data caches.
      let fresh = try client()
      let result = try await fresh.stat(path)
      try #require(result.size == length)
      let actual = try await fresh.read(path, entry: result, at: 0, count: length)
      let expected = conflict ? other : (successful || scenario == "lost" ? local : original)
      try #require(actual == expected)
      print("PASS Alpine peer", profile.kind.rawValue, scenario, length)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DOCKER_PEER"] != nil))
  func dockerPeerPublication() async throws {
    let env = ProcessInfo.processInfo.environment
    let kind = try #require(env["MOUNTLY_DOCKER_PROVIDER"].flatMap(Provider.init(rawValue:)))
    try #require(fixtureProviders.contains(kind))
    if env["MOUNTLY_DOCKER_FTPS_REFUSAL"] == "1" {
      try #require(kind == .implicitFTPS)
      let test = try ContainerPeer(env, kind: kind, scenario: "restricted")
      let client = try test.client()
      do {
        let returned = try await client.list("")
        Issue.record("Expected a refusal, got \(returned.count) entries")
      } catch let failure as Failure {
        try #require(failure.status == 502 && !failure.interrupted)
        try #require(failure.message == kind.ftpsFailure(64)?.message)
        let stats = await client.statistics()
        try #require(stats.requests == 1 && stats.bytes == 0 && !stats.connected)
        print("PASS FTPS refused without a retry or a partial listing")
      }
      return
    }
    if let mode = env["MOUNTLY_DOCKER_DOCS"], ["1", "appkit"].contains(mode) {
      let peer = try ContainerPeer(env, kind: kind, scenario: "document")
      var writable = peer.profile
      writable.localDisk = false
      writable.localEdits = false
      writable.hiddenInFinder = true
      writable.protectFinderDeletes = true
      writable.name = "Roundtrip-" + String(writable.id.uuidString.prefix(8))
      let marker = peer.base.appending(path: "mount.in-progress")
      try Data().write(to: marker, options: .withoutOverwriting)
      if mode == "appkit" {
        try await FinderRoundTrip.verifyEditorRace(writable, root: peer.base) { name in
          try peer.waitForPeer(parent(name))
        }
      } else {
        try await FinderRoundTrip.verifyDocumentRace(writable, root: peer.base) { name in
          try peer.waitForPeer(name)
        }
      }
      try FileManager.default.removeItem(at: marker)
      print("PASS mounted editor", kind.rawValue, "protected local copies", mode)
      return
    }
    if let mode = env["MOUNTLY_DOCKER_DISK"], ["1", "interrupted"].contains(mode) {
      let peer = try ContainerPeer(env, kind: kind, scenario: "overlap")
      try await peer.mountedWorkflow(
        reopen: env["MOUNTLY_DOCKER_REOPEN"] == "1", interrupted: mode == "interrupted")
      return
    }
    if env["MOUNTLY_DOCKER_LATE"] == "1" {
      for scenario in ["late-create", "late-update"] {
        try await ContainerPeer(env, kind: kind, scenario: scenario).latePublication()
      }
      return
    }
    let scenarios = [
      "single", "update", "stale", "create", "replace", "sleep", "drop", "short", "lost",
    ]
    let peers = try scenarios.map { try ContainerPeer(env, kind: kind, scenario: $0) }
    if env["MOUNTLY_DOCKER_REOPEN"] == "1" {
      let fm = FileManager.default
      let pending = try #require(peers.first?.base).appendingPathComponent("pending")
      var expected = Set(peers.filter { !$0.successful }.map(\.path))
      for client in try fm.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil) {
        for folder in try fm.contentsOfDirectory(at: client, includingPropertiesForKeys: nil) {
          let record = try PendingUpload(folder: folder)
          let peer = try #require(peers.first(where: { $0.path == record.path }))
          try #require(expected.remove(record.path) != nil)
          try peer.recover(record)
        }
      }
      try #require(expected.isEmpty)
      print("PASS Alpine recovery without a server", kind.rawValue)
      return
    }
    for peer in peers { try await peer.run() }
  }
#endif
