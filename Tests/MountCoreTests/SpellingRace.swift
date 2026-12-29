import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  /// An independent process changes the exact filename or a parent while
  /// leaving all file bytes intact. A fresh content hash alone cannot detect it.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_SPELLING_GATE"] != nil))
  func remoteSpellingDuringTransfer() async throws {
    let env = ProcessInfo.processInfo.environment
    let gate = URL(
      filePath: try #require(env["MOUNTLY_SPELLING_GATE"]), directoryHint: .isDirectory)
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    for (kind, port) in zip(fixtureProviders, ports) {
      let copying = env["MOUNTLY_NAME_RACE"] == "copy"
      var cases = Array(0..<4)
      if copying {
        if kind.web { cases.append(contentsOf: 4...7) }
        cases.append(contentsOf: 8...9)
      }
      for i in cases {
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
        let signal = gate.appendingPathComponent("\(kind.rawValue)-\(i)")
        if copying {
          try await spellingDuringCopy(
            store, signal: signal, path: path, data: data,
            index: i, root: root)
          continue
        }
        let job = try Journal(
          profile: p, path: path, size: Int64(data.count), version: "", base: root)
        try data.write(to: job.file)
        let hash = try fileDigest(job.file)
        try job.beginUpload(hash)
        let count = Mutex(0)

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

  // Share one rendezvous across both destinations. No transfer can publish
  // its file before the peer has finished changing the source name.
  private actor Peer {
    private let signal: URL
    private var started = false
    init(_ signal: URL) { self.signal = signal }

    func move() async {
      if !started {
        started = true
        do { try Data().write(to: signal, options: .withoutOverwriting) } catch {
          Issue.record(error)
          return
        }
      }
      let deadline = ContinuousClock.now.advanced(by: .seconds(10))
      let ready = signal.appendingPathExtension("ready").path
      while !FileManager.default.fileExists(atPath: ready) {
        guard ContinuousClock.now < deadline else {
          Issue.record("Rename timed out")
          return
        }
        do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
      }
    }
  }

  private func spellingDuringCopy(
    _ storage: Storage, signal: URL, path: String,
    data: Data, index: Int, root: URL
  ) async throws {
    let dest = root.appendingPathComponent(UUID().uuidString)
    let peer = Peer(signal)
    let entry = try await storage.stat(path)
    let context = "\(storage.profile.kind.rawValue) / \(index)"
    try #require(entry.size == data.count)
    let control = DownloadControl()
    if (6...7).contains(index) {
      let other = root.appendingPathComponent(UUID().uuidString)
      let results = try await storage.downloadPair(
        path, entry: entry,
        first: CopyDestination(dest), second: CopyDestination(other)
      ) { _, done, total in
        if done == total { await peer.move() }
      }
      for result in results {
        guard case .failed = result else {
          Issue.record("Published a renamed paired source \(context)")
          continue
        }
      }
      #expect(!FileManager.default.fileExists(atPath: other.path))
    } else {
      if (4...5).contains(index) {
        do {
          let checkpoint = try CopyCheckpoint(
            profile: storage.profile, path: path, entry: entry,
            destination: dest)
          try checkpoint.append(data.prefix(4))
          try checkpoint.save()
        }
        await peer.move()
      }
      @Sendable func moveWhenParked() {
        Task {
          defer { control.resume() }
          let deadline = ContinuousClock.now.advanced(by: .seconds(4))
          while control.parkedCount == 0 {
            guard ContinuousClock.now < deadline else {
              Issue.record("Not paused")
              return
            }
            do { try await Task.sleep(for: .milliseconds(5)) } catch {
              Issue.record(error)
              return
            }
          }
          await peer.move()
        }
      }
      if index >= 8 {
        control.suspendAfterVerificationForTesting()
        moveWhenParked()
      }
      do {
        try await storage.download(path, to: dest, control: control, verifiedCopy: true) {
          done, total in
          if index < 2 && done == total {
            await peer.move()
          } else if (2...3).contains(index) && done == 0 {
            control.pause()
            moveWhenParked()
          }
        }
        Issue.record("Published a renamed source \(context)")
      } catch let failure as Failure {
        #expect(
          [404, 412].contains(failure.status), "Unexpected copy failure \(context) \(failure)")
      }
      if (2...3).contains(index) {
        let reads = storage.transportHealth.operations["GET", default: 0]
        #expect(reads == 0, "Read from renamed source after pause \(context)")
      }
      if (4...5).contains(index) {
        let temp = CopyCheckpoint.folder(for: dest).appendingPathComponent("content")
        #expect(try Data(contentsOf: temp) == data.prefix(4))
      }
    }
    #expect(!FileManager.default.fileExists(atPath: dest.path))
  }
#endif
