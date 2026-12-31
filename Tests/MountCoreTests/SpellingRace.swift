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
      let folders = env["MOUNTLY_NAME_RACE"] == "folder"
      if folders {
        cases = [10, 11, 12, 13, 14, 15, 20, 21]
        if kind != .s3 { cases += [16, 17, 18, 19, 22, 23] }
      } else if copying {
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
        if p.kind.usesFTP { p.exclusiveFTPWriter = true }
        let store = try Storage(Account(p, secret: "test-only"))
        let data = Data("same content \(i)".utf8)
        let signal = gate.appendingPathComponent("\(kind.rawValue)-\(i)")
        if folders {
          try await spellingDuringFolder(
            store, signal: signal, data: data, index: i, root: root, port: ports[3])
          continue
        }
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
  actor SpellingPeer {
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

  private func spellingDuringFolder(
    _ storage: Storage, signal: URL, data: Data, index: Int, root: URL, port: Int
  ) async throws {
    let dest = root.appendingPathComponent(UUID().uuidString)
    let source = index.isMultiple(of: 2) ? "café" : "café/inner"
    let directory = index.isMultiple(of: 2) ? source.decomposedStringWithCanonicalMapping : source
    let context = "\(storage.profile.kind.rawValue) \(index) \(source)"
    let control = DownloadControl()
    let peer = SpellingPeer(signal)
    let selection = (20...21).contains(index) ? ["proof.txt": false] : nil
    if (16...19).contains(index) || index >= 22 {
      var p = Profile()
      p.name = "Recipient"
      p.kind = .s3
      p.host = "127.0.0.1"
      p.user = "fixture"
      p.allowPlain = true
      p.bucket = "mountly-test"
      p.root = "folder-out"
      p.readOnly = false
      p.port = port
      let destination = try Storage(Account(p, secret: "test-only"))
      let folder = !(18...19).contains(index)
      let target = "copy-\(storage.profile.kind.rawValue)-\(index)"
      let review = try await S3Delivery.review(
        storage, path: folder ? directory : directory + "/proof.txt",
        folder: folder, to: destination, target: target, base: root)
      if index < 22 { await peer.move() }
      do {
        try await review.run(control: control) { done, _ in
          if done == 0 && index >= 22 {
            control.pause()
            await peer.move()
            control.resume()
          }
        }
        Issue.record("Delivered renamed source \(context)")
      } catch let failure as Failure {
        #expect([404, 412].contains(failure.status), "\(context) \(failure)")
      }
      #expect(destination.transportHealth.operations["PUT", default: 0] == 0, "\(context)")
      #expect(storage.transportHealth.operations["GET", default: 0] == 0, "\(context)")
      return
    }

    if index == 10 {
      let unchanged = root.appendingPathComponent(UUID().uuidString)
      try await storage.downloadFolder(directory, to: unchanged, control: DownloadControl()) {
        _, _ in
      }
      #expect(try Data(contentsOf: unchanged.appendingPathComponent("proof.txt")) == data)
    }
    let partial = FolderCopy.staging(dest).appendingPathComponent("contents/proof.txt")
    let restart = (14...15).contains(index)
    let pause = (12...13).contains(index)
    if restart {
      let stopping = DownloadControl()
      await #expect(throws: CancellationError.self) {
        try await storage.downloadFolder(directory, to: dest, control: stopping) { done, total in
          if done == total { stopping.cancel() }
        }
      }
      try #require(try Data(contentsOf: partial) == data)
      await peer.move()
    }
    let reader = restart ? try Storage(Account(storage.profile, secret: "test-only")) : storage
    let before = reader.transportHealth.operations["GET", default: 0]
    do {
      try await reader.downloadFolder(
        directory, to: dest, control: control, selection: selection
      ) { done, total in
        if pause && done == 0 {
          control.pause()
          await peer.move()
          control.resume()
        } else if !restart && !pause && done == total {
          await peer.move()
        }
      }
      Issue.record("Published renamed batch \(context)")
    } catch let failure as Failure {
      #expect([404, 412].contains(failure.status), "\(context) \(failure)")
    }
    #expect(!FileManager.default.fileExists(atPath: dest.path), "\(context)")
    if !pause { #expect((try? Data(contentsOf: partial)) == data, "\(context)") }
    if restart || pause {
      #expect(reader.transportHealth.operations["GET", default: 0] == before, "\(context)")
    }
  }

  private func spellingDuringCopy(
    _ storage: Storage, signal: URL, path: String,
    data: Data, index: Int, root: URL
  ) async throws {
    let dest = root.appendingPathComponent(UUID().uuidString)
    let peer = SpellingPeer(signal)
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
          let checkpoint = try await CopyCheckpoint(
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
