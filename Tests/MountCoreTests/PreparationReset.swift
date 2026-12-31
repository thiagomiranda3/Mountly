import Foundation
import Synchronization
import Testing

@testable import MountCore

/// No volume is attached. All sessions use the same two remote files but
/// have independent locks, manifests, approved originals and journals.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PREPARE_RESET"] == "1"))
func resetDuringPreparation() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  try #require(ports.count == fixtureProviders.count)
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: base, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: base) }
  let journals = base.appending(path: "journals")
  for (kind, port) in zip(fixtureProviders, ports) {
    for stage in ["index", "approval", "start", "first", "last"] {
      var p = Profile()
      p.name = "Prepare-" + String(p.id.uuidString.prefix(6))
      p.kind = kind
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.root = "Preparation-" + kind.rawValue
      if kind == .sftp { p.known = try #require(env["MOUNTLY_TEST_HOSTS"]) }
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      }
      p.localDisk = true
      p.readOnly = stage == "index"
      p.localEdits = !p.readOnly
      p.keepDrafts = !p.readOnly
      if kind.usesFTP && !p.readOnly { p.exclusiveFTPWriter = true }
      let account = Account(p, secret: "test-only")
      let storage = try Storage(account)
      let directory = base.appending(path: p.id.uuidString)
      let manifest = directory.appending(path: "base.plist")
      let archive = directory.appending(path: "Originals")
      let resetAt = Mutex<Int?>(nil)
      @Sendable func reset() {
        resetAt.withLock { saved in
          guard saved == nil else { return }
          saved = storage.transportHealth.requests
          storage.resetSession()
        }
      }
      do {
        if stage == "index" {
          _ = try await Bridge.local(storage) { count in
            if count == 2 { reset() }
          }
        } else {
          _ = try await Bridge.editing(
            storage, base: base, journals: journals,
            approve: { plan, _ in
              #expect(plan.count == 2 && plan.bytes == 11)
              if stage == "approval" { reset() }
              return true
            },
            progress: { done, _ in
              if (stage == "start" && done == 0) || (stage == "first" && done == 5)
                || (stage == "last" && done == 11)
              {
                reset()
              }
            })
        }
        let before = try #require(resetAt.withLock { $0 })
        print("PREPARE_STALE", kind.rawValue, stage, storage.transportHealth.requests - before)
        Issue.record("Accepted stale \(kind) preparation at \(stage)")
        continue
      } catch let failure as Failure {
        try #require(failure.status == 502, "\(kind) \(stage) \(failure)")
      }
      let count = try #require(resetAt.withLock { $0 })
      #expect(count == storage.transportHealth.requests)
      #expect(!fm.fileExists(atPath: directory.appending(path: "OfflineStaging").path))
      let approved = stage != "approval" && stage != "index"
      #expect(fm.fileExists(atPath: manifest.path) == approved)
      if stage == "index" {
        _ = try await Bridge.local(storage)
        #expect(storage.transportHealth.requests > count)
      } else {
        let kept = stage == "last" ? 2 : (stage == "first" ? 1 : 0)
        let files = [("a.txt", "first"), ("sub/b.txt", "second")]
        for (i, file) in files.enumerated() {
          let target = EditSession.savedFile(archive, file.0)
          #expect(fm.fileExists(atPath: target.path) == (i < kept))
          if i < kept { #expect(try Data(contentsOf: target) == Data(file.1.utf8)) }
        }
        let retried = try Storage(account)
        let bridge = try await Bridge.editing(
          retried, base: base, journals: journals,
          approve: { plan, _ in
            #expect(plan.count == 2 - kept)
            return true
          })
        #expect((retried.transportHealth.requests == 0) == (kept == 2))
        for (path, value) in files {
          let bytes = try EditSession.original(
            in: archive, path: path, size: Int64(value.utf8.count), offset: 0,
            count: value.utf8.count, sealed: true)
          #expect(bytes == Data(value.utf8))
        }
        bridge.stop()
      }
      print("PREPARE_RESET", kind.rawValue, stage, "extra=0")
    }
  }
}
