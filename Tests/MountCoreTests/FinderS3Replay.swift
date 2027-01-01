#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    /// Both keys have identical bodies, length and ETag. Only one was
    /// created after the bucket enabled immutable S3 version IDs.
    func exerciseS3Replay() async throws {
      let p = try profile(.s3, hidden: true, writable: false)
      let storage = try Storage(Account(p, secret: "test-only"))
      let client = try await NetworkVolume(storage, logs: root.appending(path: "journal"))
      defer { client.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      let original = Data(repeating: 0x6D, count: (2 << 20) + 283)
      let offset = 344064
      for name in ["Unversioned", "Large"] {
        let start = try await client.call("GET", name, native)
        try #require(start.status == 200 && start.data == original)
        var resume = native
        let stamp = try #require(start["Last-Modified"])
        resume["If-Range"] = stamp
        resume["Range"] = "bytes=\(offset)-"
        let before = storage.transportHealth
        let result = try await client.call("GET", name, resume)
        let after = storage.transportHealth
        try #require(result.status == 206 && result.data == original.dropFirst(offset))
        let heads = after.operations["HEAD", default: 0] - before.operations["HEAD", default: 0]
        let reads = after.operations["GET", default: 0] - before.operations["GET", default: 0]
        print(
          "S3 REPLAY", name, "HEAD", heads, "GET", reads, "download",
          after.downloaded - before.downloaded)
        #expect(heads == 1)
        #expect(reads == (name == "Large" ? 0 : 1))
        #expect(
          after.downloaded - before.downloaded == (name == "Large" ? 0 : Int64(original.count)))
      }
      try await checkS3ReplayLifetime(storage)
    }

    private func checkS3ReplayLifetime(_ storage: Storage) async throws {
      let name = "Large"
      let token = storage.sessionGeneration
      let current = try await storage.conditionalRead(name, session: token)
      let version = try #require(current.revision)
      let entry = current.entry
      let descriptor = Mutex<Int32>(-1)
      defer { descriptor.withLock { if $0 >= 0 { _ = Darwin.close($0) } } }
      let stage = try await NativeReadStage.$beforeVerification.withValue({ fd in
        descriptor.withLock { $0 = dup(fd) }
      }) {
        try await NativeReadStage(
          storage, path: name, entry: entry, range: 0..<entry.size, session: token)
      }
      try #require(stage.revision == version)
      let hash = stage.digest
      var replay = NativeS3Replay()
      let now = ContinuousClock.now
      let first = replay.offer(stage, now: now)
      let deadline = try #require(first)
      func match(
        _ clock: ContinuousClock.Instant, key: String = "Large", session: UInt64? = nil,
        digest: Data? = nil
      ) -> Bool {
        replay.match(
          key, entry: entry, revision: version, session: session ?? token, digest: digest ?? hash,
          now: clock) != nil
      }
      #expect(match(now))
      #expect(!match(now, key: "large"))
      #expect(!match(now, session: token &+ 1))
      #expect(!match(now, digest: Data(repeating: 0, count: 32)))
      #expect(!match(deadline))
      let later = now + .milliseconds(10)
      let another = replay.offer(stage, now: later)
      #expect(another == nil)
      let rescheduled = replay.expire(now: deadline)
      #expect(rescheduled == later + NativeS3Replay.lifetime)
      #expect(match(deadline))
      let expired = replay.expire(now: later + NativeS3Replay.lifetime)
      #expect(expired == nil)
      #expect(replay.held == nil)
      let next = replay.offer(stage, now: deadline)
      #expect(next != nil)
      replay.invalidate()
      #expect(!match(deadline))
      #expect(replay.held == nil)

      try stage.checkReplay(hash)
      // Corrupt only the anonymous file of this isolated, unpublished
      // stage. A changed prefix must fail even for an unchanged suffix.
      let fd = descriptor.withLock { $0 }
      var info = stat()
      try #require(
        fd >= 0 && fstat(fd, &info) == 0 && info.st_nlink == 0 && info.st_size == entry.size)
      var byte: UInt8 = 0
      try #require(pwrite(fd, &byte, 1, 11) == 1)
      #expect(throws: Failure.self) { try stage.checkReplay(hash) }
      print("PASS S3 replay expiry, replacement, session, digest and damaged prefix")
    }
  }
#endif
