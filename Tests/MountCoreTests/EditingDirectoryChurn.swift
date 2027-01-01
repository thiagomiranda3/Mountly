import Foundation
import Testing

@testable import MountCore

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_REVIEW_MOUNTS"] != nil))
  func editingDirectoryChurn() async throws {
    let env = ProcessInfo.processInfo.environment
    let trials = try #require(env["MOUNTLY_REVIEW_MOUNTS"].flatMap(Int.init))
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    let index = try #require(fixtureProviders.firstIndex(of: .dav))
    try #require(ports.count == fixtureProviders.count && (1...200).contains(trials))
    let fm = FileManager.default
    var failures = 0
    for trial in 0..<trials {
      var p = Profile()
      p.kind = .dav
      p.name = "Trial-" + String(p.id.uuidString.prefix(8))
      p.root = "Workspace-" + p.kind.rawValue
      p.host = "127.0.0.1"
      p.port = ports[index]
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.localEdits = true
      p.autoUpload = true
      let client = try Storage(Account(p, secret: "test-only"))
      let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let bridge = try await Bridge.editing(
        client, base: root.appendingPathComponent("disks"),
        journals: root.appendingPathComponent("logs"))
      let session = try #require(bridge.edits)
      let point = try await Mount.attach(bridge)
      var stage = "mount"
      do {
        let tagged = point.appendingPathComponent("Tagged.txt")
        let before = await client.statistics().requests
        for index in 0..<4 {
          stage = "tagging \(index)"
          try Data("Tagged".utf8).write(to: tagged, options: .withoutOverwriting)
          let first = try #require(try await session.review(only: "Tagged.txt").first)
          try AttributeFixture.attach(tagged)
          await #expect(throws: Failure.self) { try await session.publish(first) }
          await #expect(throws: Failure.self) { try await session.automaticChange("Tagged.txt") }
          let marked = try #require(try await session.review(only: "Tagged.txt").first)
          #expect(marked.metadata.contains([.tags, .resourceFork, .attributes]))
          try AttributeFixture.verify(tagged)
          try fm.removeItem(at: tagged)
          let marker = "._Trial-\(index)"
          await session.onNextReviewScan { folder in
            try Data("helper".utf8).write(
              to: folder.appendingPathComponent(marker), options: .withoutOverwriting)
          }
          stage = "helper created between scans \(index)"
          #expect(try await session.review().isEmpty)
          await session.onNextReviewScan { folder in
            try FileManager.default.removeItem(at: folder.appendingPathComponent(marker))
          }
          stage = "helper removed between scans \(index)"
          #expect(try await session.review().isEmpty)
          stage = "first full scan after deletion \(index)"
          let initial = try await session.review()
          #expect(initial.isEmpty)
        }
        let changed = point.appendingPathComponent("Later.txt")
        stage = "rejecting a user file created between scans"
        await session.onNextReviewScan { folder in
          try Data("pending".utf8).write(
            to: folder.appendingPathComponent("Later.txt"),
            options: .withoutOverwriting)
        }
        await #expect(throws: Failure.self) { try await session.review() }
        stage = "checking visible file"
        let full = try await session.review()
        #expect(full.map(\.path) == ["Later.txt"])
        #expect(try Data(contentsOf: changed) == Data("pending".utf8))
        let lock = point.appendingPathComponent(".~lock.Later.txt#")
        stage = "rejecting late editor marker"
        await session.onNextReviewScan { _ in
          try Data("another editor".utf8).write(to: lock, options: .withoutOverwriting)
        }
        await #expect(throws: Failure.self) { try await session.review() }
        #expect(try Data(contentsOf: lock) == Data("another editor".utf8))
        #expect(client.transportHealth.operations["PUT", default: 0] == 0)
        print("MOUNT_REVIEW", trial, "visible", full.count, "initial requests", before)
      } catch {
        print("MOUNT_REVIEW FAILED", trial, stage, error)
        failures += 1
        Issue.record(error)
      }
      try await Mount.ejectImage(point, owner: bridge)
      try await session.sealAfterEjection(point)
      bridge.stop()
      rmdir(point.path)
      try fm.removeItem(at: root)
    }
    if failures == 0 { print("PASS mounted metadata removals and visible changes", trials) }
  }
#endif
