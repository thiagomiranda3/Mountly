#if DEBUG
  import CryptoKit
  import Foundation
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    /// Replay the date-based suffix requests seen when WebDAVFS closes
    /// and immediately reopens an AppleDouble before its GET has drained.
    func exerciseContinuation(_ kind: Provider) async throws {
      let p = try profile(kind, hidden: true, writable: false)
      let account = Account(p, secret: "test-only")
      let storage = try Storage(account)
      let client = try await NetworkVolume(storage, logs: root.appending(path: "journal"))
      defer { client.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      for (name, length, offset) in [
        ("Small", 4101, 4001), ("._Report", 265955, 212992),
        ("Large", (2 << 20) + 283, 228675),
      ] {
        let original = Data(repeating: 0x6D, count: length)
        let head = try await client.call("HEAD", name, native)
        let stamp = try #require(head["Last-Modified"])
        var resume = native
        resume["If-Range"] = stamp
        resume["Range"] = "bytes=\(offset)-"
        let noPrefix = try await client.call("GET", name, resume)
        #expect(noPrefix.status == 412 && noPrefix.data.isEmpty)
        let start = try await client.call("GET", name, native)
        try #require(
          start.status == 200 && start.data == original && start["Last-Modified"] == stamp)
        for rejected in [
          ["Range": "bytes=\(offset)-\(offset+3)"],
          ["Range": "bytes=0-"], ["Range": "bytes=-100"],
          ["If-Range": "Mon, 16 Aug 1999 12:00:00 GMT"],
          ["If-Range": "W/\"stale\""], ["If-Range": "\"other\""],
        ] {
          let request = resume.merging(rejected) { _, value in value }
          let wrong = try await client.call("GET", name, request)
          #expect(wrong.status == 412 && wrong.data.isEmpty)
        }
        let result = try await client.call("GET", name, resume)
        print("NATIVE RESUME", kind.rawValue, name, result.status, result.data.count)
        #expect(result.status == 206)
        #expect(result["Content-Range"] == "bytes \(offset)-\(length-1)/\(length)")
        #expect(result.data == original.suffix(length - offset))
        let reopened = try await client.call("GET", name, resume)
        #expect(reopened.status == 206 && reopened.data == result.data)
        storage.resetSession()
        let stale = try await client.call("GET", name, resume)
        #expect(stale.status == 412 && stale.data.isEmpty)
      }
      let name = "Changed"
      let original = Data(repeating: 0x6D, count: 265955)
      let first = try await client.call("GET", name, native)
      try #require(first.status == 200 && first.data == original)
      var resume = native
      let modified = try #require(first["Last-Modified"])
      resume["If-Range"] = modified
      resume["Range"] = "bytes=228675-"
      var updated = original
      // A tail-only comparison would miss a change in the prefix.
      updated[12] ^= 1
      let file = root.appending(path: "Peer-" + kind.rawValue)
      try updated.write(to: file, options: .withoutOverwriting)
      let other = try profile(kind, hidden: true, writable: true)
      try Remote(Account(other, secret: "test-only")).call(other.url(name), upload: file)
      let refusal = try await client.call("GET", name, resume)
      #expect(refusal.status == 412 && refusal.data.isEmpty)
      // Carry the old digest into a read with the new entry even on
      // servers which normally reject the request by ETag or timestamp.
      // Both the small and the spilled suffix are identical in both
      // versions. Only rechecking the skipped prefix can reject them.
      let session = storage.sessionGeneration
      let current = try await storage.conditionalEntry(name, session: session)
      let previous = Data(SHA256.hash(data: original))
      for start: Int64 in [228675, 128] {
        do {
          _ = try await NativeReadStage(
            storage, path: name, entry: current, range: start..<current.size, session: session,
            resume: previous)
          Issue.record("A changed prefix was accepted at offset \(start)")
        } catch let error as Failure {
          #expect(error.status == 412)
        }
      }
      print("NATIVE RESUME REFUSAL", kind.rawValue, refusal.status)
    }
  }
#endif
