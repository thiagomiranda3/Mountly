import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  /// Stall the real transport queue between requests, never a cooperative
  /// executor. A listing and a range from another folder must finish before
  /// the writer is released. The timeout keeps regressions from hanging CI.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RESPONSIVE"] == "1"))
  func readDuringUpload() async throws {
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for (kind, port) in zip(fixtureProviders, ports) {
      var p = Profile()
      p.name = "Mountly-Test-" + UUID().uuidString.prefix(7)
      p.hideLocalDisk = true
      p.kind = kind
      p.port = port
      p.host = "127.0.0.1"
      p.user = "fixture"
      p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      p.allowPlain = true
      p.readOnly = false
      p.root = "Interactive-" + kind.rawValue
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      }
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      let client = try Storage(Account(p, secret: "test-only"))
      if env["MOUNTLY_RESPONSIVE_MOUNT"] == "1" {
        let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bridge = try Bridge(client, journalRoot: root)
        defer { bridge.stop() }
        defer { rmdir(base.path) }
        let point = try await Mount.attach(bridge, base: base)
        defer { rmdir(point.path) }
        do {
          try await exerciseUpload(client, root: root, mounted: point)
        } catch {
          try await Mount.detach(point)
          throw error
        }
        try await Mount.detach(point)
      } else {
        try await exerciseUpload(client, root: root, mounted: nil)
      }
    }
  }

  /// Exercise mount_webdav and the same filesystem calls Finder uses.
  /// Avoid blocking the Swift executor that must serve the mounted volume.
  private func browseMounted(_ point: URL) async throws -> Duration {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(
          with: Result {
            let start = ContinuousClock.now
            let view = point.appendingPathComponent("Viewing")
            let names = try FileManager.default.contentsOfDirectory(atPath: view.path)
            let content = try Data(contentsOf: view.appendingPathComponent("note.txt"))
            let current = try FileManager.default.contentsOfDirectory(
              atPath: point.appendingPathComponent("Incoming").path)
            guard names == ["note.txt"], content == Data("local view".utf8), current == ["keep.txt"]
            else { throw Failure("Unexpected directory while uploading: \(names), \(current)") }
            return start.duration(to: .now)
          })
      }
    }
  }

  private func queuedRequest(
    _ client: Storage, path: String, reset: Bool
  ) async throws {
    let (pending, signal) = AsyncStream<Void>.makeStream()
    let blocked = Task {
      defer { signal.finish() }
      return try await Storage.$readEnqueued.withValue({ signal.yield() }) {
        try await client.stat(path, browsing: true)
      }
    }
    var queued = false
    for await _ in pending {
      queued = true
      break
    }
    try #require(queued)
    if reset {
      client.resetSession()
      do {
        _ = try await blocked.value
        Issue.record("Read crossed the session boundary")
      } catch let failure as Failure {
        #expect(failure.status == 502)
      }
    } else {
      blocked.cancel()
      await #expect(throws: CancellationError.self) { try await blocked.value }
    }
  }

  private func exerciseUpload(_ client: Storage, root: URL, mounted: URL?) async throws {
    let p = client.profile
    let kind = p.kind
    let reset = ProcessInfo.processInfo.environment["MOUNTLY_RESPONSIVE_RESET"] == "1"
    let count = (kind == .s3 ? 16 << 20 : 1 << 20) + 5
    let path = "Incoming/upload.bin"
    let job = try Journal(profile: p, path: path, size: Int64(count), version: "", base: root)
    try Data(repeating: 65, count: count).write(to: job.file)
    let digest = try fileDigest(job.file)
    try job.beginUpload(digest)
    let resume = DispatchSemaphore(value: 0)
    let expired = Mutex(false)
    let (stopped, signal) = AsyncStream<Void>.makeStream()
    // A Finder request can already be in line *before* the writer starts
    // sending its body. Reproduce this ordering without a timer or polling.
    let queued = DispatchSemaphore(value: 0)
    let probe = Mutex<Task<[Entry], Error>?>(nil)
    try await client.observeWriteStages { [weak client] stage in
      if stage == "preflight", let client {
        let task = Task.detached {
          try await Storage.$readEnqueued.withValue({ queued.signal() }) {
            try await client.finderList(reset ? "Viewing" : "Incoming")
          }
        }
        probe.withLock { $0 = task }
        if queued.wait(timeout: .now() + 2) == .timedOut { Issue.record("Early request missing") }
        return
      }
      guard stage == (kind == .s3 ? "firstPart" : "staged") else { return }
      signal.yield()
      if resume.wait(timeout: .now() + (mounted == nil ? 2 : 6)) == .timedOut {
        expired.withLock { $0 = true }
      }
    }
    let writer = Task {
      defer { signal.finish() }
      return try await client.apply(.put(job.file, nil), to: path, expected: digest, journal: job)
    }
    var observed = false
    var readError: Error?
    var targetRead: Task<Entry, Error>?
    let finished = Mutex(false)
    for await _ in stopped {
      observed = true
      defer { resume.signal() }
      do {
        let early = try #require(probe.withLock { $0 })
        let previous = try await early.value
        #expect(previous.map(\.name) == [reset ? "note.txt" : "keep.txt"])
        try #require(!expired.withLock { $0 }, "A read queued during preflight stalled")
        let activity = try await inspectBusyVolume(client)
        activity.cancel()
        await #expect(throws: CancellationError.self) { try await activity.value }
        try await queuedRequest(client, path: path, reset: false)
        try #require(!expired.withLock { $0 }, "Cancellation waited for publication")
        if !reset {
          targetRead = Task {
            defer { finished.withLock { $0 = true } }
            return try await client.stat(path, browsing: true)
          }
        }
        let prior = client.transportHealth.requests
        if let mounted {
          let elapsed = try await browseMounted(mounted)
          print("MOUNTED_READ", kind.rawValue, elapsed)
          #expect(client.transportHealth.requests > prior)
        }
        let before = client.transportHealth.requests
        let cancelled = Task {
          withUnsafeCurrentTask { $0?.cancel() }
          _ = try await client.finderList("Cancel")
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let uploading = try await client.stat("Incoming", browsing: true)
        #expect(uploading.directory)
        let sameFolder = try await client.finderList("Incoming")
        #expect(client.transportHealth.requests == before)
        #expect(sameFolder.map(\.name) == ["keep.txt"])
        let names = try await client.finderList("").map(\.name)
        #expect(Set(names) == ["Incoming", "Viewing", "Large"])
        let stable = try await client.search("Incoming", query: "KEEP")
        try #require(!expired.withLock { $0 }, "Panel search waited for publication")
        #expect(stable.entries.map(\.name) == ["keep.txt"] && stable.total == 1)
        let result = try await client.search("Viewing", query: "note")
        #expect(result.entries.map(\.name) == ["note.txt"])
        let revealed = try await client.visiblePath("Viewing/note.txt", pages: FolderPages())
        #expect(revealed == "Viewing/note.txt")
        let start = ContinuousClock.now
        let directory = try await client.stat("Viewing", browsing: true)
        #expect(directory.directory)
        let entries = try await client.finderList("Viewing")
        let listed = ContinuousClock.now
        #expect(entries.map(\.name) == ["note.txt"])
        let name = "Viewing/note.txt"
        let file = try await client.stat(name, browsing: true)
        let content = try await client.networkRead(name, entry: file, at: 0, count: 10)
        let done = ContinuousClock.now
        #expect(content == Data("local view".utf8))
        let peer = "Incoming/keep.txt"
        let sibling = try await client.stat(peer, browsing: true)
        let other = try await client.networkRead(peer, entry: sibling, at: 0, count: 4)
        #expect(other == Data("keep".utf8))
        let movie = "Large/video.bin"
        let video = try await client.stat(movie, browsing: true)
        let whole = (2 << 20) + 7
        try #require(video.size == Int64(whole))
        var received = 0
        try await client.consume(movie, entry: video, range: 0..<video.size, browsing: true) {
          part in
          try #require(part == Data(repeating: 86, count: part.count))
          received += part.count
        }
        #expect(received == whole)
        #expect(client.bulkAvailable)
        #expect(!finished.withLock { $0 }, "Target was read before the write had finished")
        #expect(!expired.withLock { $0 }, "\(kind) waited for the upload")
        #expect(client.activeReservations > 0)
        for _ in 0..<3 {
          #expect(AuxiliaryRead(p) == nil, "A refused reader must not release the owner's slot")
        }
        var limited = p
        limited.bandwidth = 100
        #expect(AuxiliaryRead(limited) == nil)
        #expect(AuxiliaryRead(p) == nil)
        if reset {
          let previous = client.transportHealth.requests
          try await queuedRequest(client, path: path, reset: true)
          await #expect(throws: Failure.self) { try await client.finderList("Incoming") }
          await #expect(throws: Failure.self) { try await client.finderList("Viewing") }
          #expect(previous == client.transportHealth.requests)
          #expect(!expired.withLock { $0 })
        }
        print(
          "DURING_UPLOAD", kind.rawValue, "list", listed - start, "open", done - listed,
          "blocked", expired.withLock { $0 })
      } catch { readError = error }
      break
    }
    #expect(observed)
    if reset {
      do {
        _ = try await writer.value
        Issue.record("Old upload continued after session reset")
      } catch let failure as Failure {
        #expect(failure.status == 502)
      }
      if let readError { throw readError }
      #expect(client.activeReservations == 0)
      try job.record("unconfirmed")
      let reopened = try PendingUpload(folder: job.folder)
      let copy = root.appendingPathComponent(UUID().uuidString)
      #expect(try reopened.export(to: copy))
      #expect(try fileDigest(copy) == digest)
      #expect(try await client.stat("Viewing/note.txt", browsing: true).size == 10)
      print(
        "PASS stopped publication, discarded old views, recovered original bytes", kind.rawValue)
      return
    }
    let published = try await writer.value
    #expect(published?.size == Int64(count))
    try job.confirmed()
    let target = try await targetRead?.value
    if let readError { throw readError }
    #expect(target == published)
    #expect(client.activeReservations == 0)
    #expect(try await client.stat(path) == published)
  }
#endif
