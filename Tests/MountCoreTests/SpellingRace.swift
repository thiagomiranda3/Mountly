import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  /// An independent process changes the exact filename or a parent while
  /// leaving all file bytes intact. A fresh content hash alone cannot detect it.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_SPELLING_GATE"] != nil))
  func remoteSpellingAfterPublication() async throws {
    let env = ProcessInfo.processInfo.environment
    let gate = URL(
      filePath: try #require(env["MOUNTLY_SPELLING_GATE"]), directoryHint: .isDirectory)
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    for (kind, port) in zip(fixtureProviders, ports) {
      for i in 0..<4 {
        var p = Profile()
        p.name = "Spelling"
        p.kind = kind
        p.host = "127.0.0.1"
        p.port = port
        p.user = "fixture"
        p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
        p.allowPlain = true
        p.readOnly = false
        p.root = "Spelling-\(kind.rawValue)/run-\(i)"
        if kind == .s3 {
          p.bucket = "mountly-test"
          p.root = "prefix/" + p.root
        }
        let type = i.isMultiple(of: 2) ? "file" : "folder"
        let path = type == "file" ? "café.txt" : "café/proof.txt"
        let stage = i < 2 ? "verifying" : "checkedBytes"
        let context = "\(kind.rawValue) \(type) \(stage)"
        let store = try Storage(Account(p, secret: "test-only"))
        let data = Data("same content \(i)".utf8)
        let job = try Journal(
          profile: p, path: path, size: Int64(data.count), version: "", base: root)
        try data.write(to: job.file)
        let hash = try fileDigest(job.file)
        try job.beginUpload(hash)
        let count = Mutex(0)
        let signal = gate.appendingPathComponent("\(kind.rawValue)-\(i)")
        try await store.observeWriteStages { phase in
          guard phase == stage else { return }
          count.withLock { $0 += 1 }
          do { try Data().write(to: signal, options: .withoutOverwriting) } catch {
            Issue.record(error)
            return
          }
          let deadline = ContinuousClock.now.advanced(by: .seconds(10))
          let ready = signal.appendingPathExtension("ready").path
          while !FileManager.default.fileExists(atPath: ready) {
            guard ContinuousClock.now < deadline else {
              Issue.record("No peer \(context)")
              return
            }
            Thread.sleep(forTimeInterval: 0.01)
          }
        }
        do {
          try await store.apply(.put(job.file, nil), to: path, expected: hash, journal: job)
          Issue.record("Confirmed a different spelling \(context)")
        } catch let error as Failure {
          #expect(error.status == 412, "Expected conflict \(context) \(error)")
          if error.status == 412 { try job.record("conflict") }
        }
        #expect(count.withLock { $0 } == 1)
        let pending = try PendingUpload(folder: job.folder)
        #expect(pending.state == "conflict")
        #expect(pending.path.utf8.elementsEqual(path.utf8))
        #expect(try pending.hasVerifiedPayload())
        #expect(try Data(contentsOf: job.file) == data)
      }
    }
  }
#endif
