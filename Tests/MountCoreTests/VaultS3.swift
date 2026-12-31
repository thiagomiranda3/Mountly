import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test func vaultPublicationRequiresExplicitWritableS3NetworkProfile() {
  var target = Profile()
  target.kind = .s3
  target.readOnly = true
  #expect(!target.acceptsS3Vault)
  target.readOnly = false
  #expect(target.acceptsS3Vault)
  target.localEdits = true
  #expect(!target.acceptsS3Vault)
  target.localEdits = false
  for kind in Provider.allCases where kind != .s3 {
    target.kind = kind
    #expect(!target.acceptsS3Vault)
  }
}

#if DEBUG
  /// The Swift process never receives a production profile. Only the
  /// disposable loopback server from vault_s3.py can participate.
  struct VaultPeer {
    let root: URL
    let profile: Profile
    var history: URL { root.appending(path: "History", directoryHint: .isDirectory) }
    var fm: FileManager { .default }

    init(_ env: [String: String]) throws {
      let peer = try ContainerPeer(env, kind: .s3, scenario: "vault")
      root = peer.base
      var configuration = peer.profile
      configuration.id = try #require(env["MOUNTLY_VAULT_S3_ID"].flatMap(UUID.init(uuidString:)))
      profile = configuration
    }

    func client() throws -> Storage { try Storage(Account(profile, secret: "test-only")) }

    func record(_ name: String, _ text: String) throws {
      try Data(text.utf8).write(to: root.appending(path: name), options: .withoutOverwriting)
    }

    func build(_ tool: URL) async throws {
      let password = try String(contentsOf: root.appending(path: "secret"), encoding: .utf8)
      let config = root.appending(path: "config", directoryHint: .isDirectory)
      let parent = try await LocalCopyFolder.inspect(root)
      let writer = try LocalVault(password: password, binary: tool, base: config)
      let input = root.appending(path: "input", directoryHint: .isDirectory)
      let file = try await LocalVault.select(input.appending(path: "Café.bin"))
      let one = root.appending(path: "one", directoryHint: .isDirectory)
      try writer.seal(file, to: one, in: parent) { _ in }
      let selection = try await LocalVault.collect([
        input.appending(path: "Café.bin"),
        input.appending(path: "Photos", directoryHint: .isDirectory),
      ])
      let many = root.appending(path: "many", directoryHint: .isDirectory)
      try writer.seal(selection, to: many, in: parent) { _, _, _ in }
      for directory in [one, many] {
        try Data("Finder detail".utf8).write(
          to: directory.appending(path: ".DS_Store"), options: .withoutOverwriting)
        let source = try await LocalCopyFolder.inspect(directory)
        let contents = try writer.inspectContents(directory, in: source)
        let identity = try #require(try await contents.verify(identify: true).reference)
        try record(directory.lastPathComponent + ".id", identity.text)
        if case .collection(let tree) = contents {
          try record("receipt", try #require(tree.index.paths[VaultCatalog.marker]))
          try record("empty", try #require(tree.index.paths["Photos/Empty"]))
        }
      }
      try selection.check()
    }

    func plan(_ kind: String, tool: URL, client: Storage, exclusions: Bool = false)
      async throws -> S3VaultUpload
    {
      let password = try String(contentsOf: root.appending(path: "secret"), encoding: .utf8)
      let config = root.appending(path: "config", directoryHint: .isDirectory)
      let reader = try LocalVault(password: password, binary: tool, base: config)
      let local = root.appending(path: kind, directoryHint: .isDirectory)
      let folder = try await LocalCopyFolder.inspect(local)
      let contents = try reader.inspectContents(local, in: folder)
      let reference = try VaultReference(
        String(contentsOf: root.appending(path: kind + ".id"), encoding: .utf8))
      if exclusions {
        let wrong = try VaultReference("MV1-" + String(repeating: "0", count: 64))
        await #expect(throws: Failure.self) {
          try await contents.reviewS3Vault(for: client, expecting: wrong)
        }
        var other = profile
        other.readOnly = true
        let readOnly = try Storage(Account(other, secret: "test-only"))
        await #expect(throws: Failure.self) { try await contents.reviewS3Vault(for: readOnly) }
        other.readOnly = false
        other.root = Array(repeating: String(repeating: "a", count: 240), count: 4)
          .joined(separator: "/")
        let tooLong = try Storage(Account(other, secret: "test-only"))
        await #expect(throws: Failure.self) { try await contents.reviewS3Vault(for: tooLong) }
      }
      let review = try await contents.reviewS3Vault(for: client, expecting: reference)
      try #require(review.verified.reference == reference)
      return review
    }

    func measure(_ tool: URL) async throws {
      let storage = try client()
      let approved = try await plan("many", tool: tool, client: storage)
      try record("many.prefix", approved.prefix)
      let baseline = try ProcessSample()
      let start = ContinuousClock.now
      try await approved.send(to: storage, control: DownloadControl(), recordingAt: history)
      let duration = start.duration(to: .now)
      let after = try ProcessSample()
      try #require(try await S3BatchRecord.history(profile.id, base: history).total == 0)
      print(
        "S3VAULT", approved.count, "objects", approved.verified.folders, "folders",
        duration, "CPU_us", after.cpu - baseline.cpu, "physical_delta",
        Int64(after.memory) - Int64(baseline.memory), "peak_RSS_delta", after.peak - baseline.peak)
    }

    func send(_ tool: URL) async throws {
      let store = try client()
      let first = try await plan("one", tool: tool, client: store, exclusions: true)
      let remount = try client()
      #expect(throws: Failure.self) { try first.requireDestination(remount) }
      store.resetSession()
      await #expect(throws: Failure.self) {
        try await first.send(to: store, control: DownloadControl(), recordingAt: history)
      }
      let replaced = try await plan("one", tool: tool, client: store)
      let saved = root.appending(path: "held", directoryHint: .isDirectory)
      try fm.moveItem(at: replaced.local, to: saved)
      try fm.copyItem(at: saved, to: replaced.local)
      await #expect(throws: Failure.self) {
        try await replaced.send(to: store, control: DownloadControl(), recordingAt: history)
      }
      try fm.moveItem(at: replaced.local, to: root.appending(path: "replacement"))
      try fm.moveItem(at: saved, to: replaced.local)
      let cancelled = try await plan("many", tool: tool, client: store)
      let stopped = DownloadControl()
      stopped.cancel()
      await #expect(throws: CancellationError.self) {
        try await cancelled.send(to: store, control: stopped, recordingAt: history)
      }
      try #require(!fm.fileExists(atPath: history.path))
      print(
        "PASS remount, session change, wrong ID, read-only, overlong key, replaced directory, cancellation"
      )
      var prefixes = Set<String>()
      for name in ["one", "many", "race", "lost", "extra", "pause", "tamper", "last"] {
        let review = try await plan(name == "one" ? "one" : "many", tool: tool, client: store)
        let fresh = prefixes.insert(review.prefix).inserted
        try #require(fresh)
        try #require(
          try fm.contentsOfDirectory(atPath: root.appending(path: "config").path).isEmpty)
        try record(name + ".prefix", review.prefix)
        let control = DownloadControl()
        if name == "one" || name == "many" {
          try await review.send(to: store, control: control, recordingAt: history)
          try #require(try await S3BatchRecord.history(profile.id, base: history).total == 0)
        } else {
          do {
            try await review.send(to: store, control: control, recordingAt: history) { event in
              if name == "pause", case .checkingPrefix = event {
                store.resetSession()
              }
            }
            Issue.record("Invalid vault publication succeeded for \(name)")
          } catch {
            try #require(error is Failure || error is CancellationError)
          }
        }
        await #expect(throws: Failure.self) {
          try await review.send(to: store, control: DownloadControl(), recordingAt: history)
        }
        print("PASS S3 vault", name, review.count, review.bytes)
      }
    }
  }
#endif

#if DEBUG
  extension VaultPeer {
    func verifyRemote(_ phase: String) async throws {
      var readOnly = profile
      readOnly.readOnly = true
      let store = try Storage(Account(readOnly, secret: "test-only"))
      for missing in ["History", "secret", "one", "many", "input"] {
        try #require(!fm.fileExists(atPath: root.appending(path: missing).path))
      }
      func review(_ scenario: String, as source: String) async throws -> S3VaultCheck {
        let prefix = try String(
          contentsOf: root.appending(path: scenario + ".prefix"), encoding: .utf8)
        let ref = try VaultReference(
          String(contentsOf: root.appending(path: source + ".id"), encoding: .utf8))
        let location = scenario == "one" ? prefix : readOnly.vaultAddress(prefix)
        return try await S3VaultCheck.review(
          on: store, location: location, expecting: ref, control: DownloadControl())
      }
      if phase.hasPrefix("save-") {
        let plan = try await review("one", as: phase == "save-wrong" ? "many" : "one")
        try await interruptedSave(phase, plan: plan, store: store)
        return
      }
      if phase == "download" {
        let parent = try await LocalCopyFolder.inspect(root)
        for name in ["one", "many"] {
          let target = root.appending(path: "saved-" + name, directoryHint: .isDirectory)
          let plan = try await review(name, as: name)
          let control = DownloadControl()
          let completed = Mutex<Int64>(0)
          try await plan.save(on: store, to: target, in: parent, control: control) { done, total in
            #expect(total == plan.bytes && done <= total)
            let first = completed.withLock { amount in
              defer { amount = done }
              return amount == 0
            }
            if name == "many" && first {
              control.pause()
              control.resume()
            }
          }
          try #require(completed.withLock { $0 } == plan.bytes)
          let before = await store.statistics().requests
          await #expect(throws: Failure.self) {
            try await plan.save(on: store, to: target, in: parent, control: DownloadControl())
          }
          #expect(await store.statistics().requests == before)
        }
        print("PASS two local ciphertext copies, pause, no password, no overwrite or repeated GET")
        return
      }
      if phase == "preview" {
        let plan = try await review("many", as: "many")
        try #require(plan.count == 5 && plan.bytes > 262147)
        let cancelled = DownloadControl()
        cancelled.cancel()
        await #expect(throws: CancellationError.self) {
          try await plan.verify(on: store, control: cancelled)
        }
        print("PASS preview and cancellation without payloads")
        return
      }
      if phase == "late" || phase == "corrupt" {
        let selected = try await review("last", as: "many")
        await #expect(throws: Failure.self) {
          try await selected.verify(on: store, control: DownloadControl())
        }
        print("PASS rejecting remote ciphertext", phase)
        return
      }
      for name in ["one", "many", "last"] {
        let plan = try await review(name, as: name == "one" ? "one" : "many")
        try #require(plan.count == (name == "one" ? 2 : 5) && plan.bytes > 262147)
        let control = DownloadControl()
        let completed = Mutex<Int64>(0)
        try await plan.verify(on: store, control: control) { done, total in
          #expect(total == plan.bytes && done <= total)
          let first = completed.withLock { value in
            defer { value = done }
            return value == 0
          }
          if first && name == "many" {
            control.pause()
            control.resume()
          }
        }
        let observed = completed.withLock { $0 }
        try #require(observed == plan.bytes)
      }
      for name in ["race", "lost", "extra", "pause", "tamper", "one"] {
        await #expect(throws: Failure.self) {
          let invalid = try await review(name, as: "many")
          try await invalid.verify(on: store, control: DownloadControl())
        }
      }
      let plan = try await review("many", as: "many")
      let stop = DownloadControl()
      await #expect(throws: CancellationError.self) {
        try await plan.verify(on: store, control: stop) { _, _ in stop.cancel() }
      }
      await #expect(throws: Failure.self) {
        try await plan.verify(on: store, control: DownloadControl()) { _, _ in store.resetSession()
        }
      }
      let other = try Storage(Account(readOnly, secret: "test-only"))
      await #expect(throws: Failure.self) {
        try await plan.verify(on: other, control: DownloadControl())
      }
      try #require(!fm.fileExists(atPath: history.path))
      print(
        "PASS S3 ID without history, password or source, pause, cancellation, remount, wrong ID and incomplete trees"
      )
    }

    func inspect() async throws {
      var readOnly = profile
      readOnly.readOnly = true
      let store = try Storage(Account(readOnly, secret: "test-only"))
      let rows = try await S3BatchRecord.history(profile.id, base: history)
      var expected = [String: String]()
      for name in ["race", "lost", "extra", "pause", "tamper", "last"] {
        let prefix = try String(contentsOf: root.appending(path: name + ".prefix"), encoding: .utf8)
        expected[prefix] = name
      }
      try #require(rows.total == expected.count)
      var records = rows.records
      var page = rows
      while page.last < page.total {
        page = try await S3BatchRecord.history(profile.id, index: page.index + 1, base: history)
        try #require(page.first == records.count + 1 && page.total == rows.total)
        records += page.records
      }
      for row in records {
        let record = try await S3BatchRecord.load(row, profile: readOnly, base: history)
        let scenario = expected.removeValue(forKey: record.prefix)
        let name = try #require(scenario)
        try #require(record.header.local.isEmpty && record.header.vault)
        let token = store.sessionGeneration
        if name == "extra" {
          await #expect(throws: Failure.self) {
            try await record.check(using: store, session: token)
          }
          continue
        }
        let result = try await record.check(using: store, session: token)
        switch name {
        case "race":
          try #require(record.confirmed == 0 && result.count(.different) == 1)
          try #require(result.count(.missing) == record.count - 1)
        case "lost":
          try #require(record.confirmed == 1 && result.count(.unconfirmed) == 1)
          try #require(result.count(.missing) == record.count - 2)
        case "pause":
          try #require(result.count(.confirmed) == record.count - 1 && result.count(.missing) == 1)
        case "tamper":
          try #require(result.count(.different) == 1 && result.count(.missing) == 1)
        case "last":
          try #require(result.count(.confirmed) == record.count - 1)
          try #require(result.count(.unconfirmed) == 1 && result.count(.missing) == 0)
        default:
          Issue.record("Unexpected recovered batch")
        }
      }
      try #require(expected.isEmpty)
      print(
        "PASS vault recovery after process restart without local files, key or write permission")
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_VAULT_S3_PHASE"] != nil))
  func s3EncryptedVaultFixture() async throws {
    let env = ProcessInfo.processInfo.environment
    let peer = try VaultPeer(env)
    switch env["MOUNTLY_VAULT_S3_PHASE"] {
    case "build": try await peer.build(URL(filePath: try #require(env["MOUNTLY_RCLONE"])))
    case "send":
      try await S3VaultListing.$pageLimit.withValue(2) {
        try await peer.send(URL(filePath: try #require(env["MOUNTLY_RCLONE"])))
      }
    case "scale": try await peer.measure(URL(filePath: try #require(env["MOUNTLY_RCLONE"])))
    case "inspect": try await peer.inspect()
    case let stage?
    where stage.hasPrefix("save-")
      || ["preview", "confirm", "download", "late", "corrupt"].contains(stage):
      try await S3VaultListing.$pageLimit.withValue(2) {
        try await peer.verifyRemote(stage)
      }
    default: Issue.record("Unknown S3 vault phase")
    }
  }
#endif
