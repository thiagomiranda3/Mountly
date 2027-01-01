#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// An AppleDouble-shaped name alone must never cause loss of user
    /// bytes. Drive the same WebDAV requests as macOS and independently
    /// inspect the actual servers once the bridge has stopped.
    func exerciseCompanions(_ kind: Provider) async throws {
      var p = try profile(kind, hidden: true, writable: true)
      p.protectFinderDeletes = true
      let account = Account(p, secret: "test-only")
      let journal = root.appending(path: "companion-jobs")
      let storage = try Storage(account)
      let bridge = try await NetworkVolume(storage, logs: journal)
      defer { bridge.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      let server = Remote(account)
      func remote(_ name: String) throws -> Entry? {
        try server.list("").first { $0.name == name }
      }
      func write(_ name: String, token: String, data: Data) async throws {
        var h = native
        h["If"] = "(" + token + ")"
        let response = try await bridge.call("PUT", name, h, data: data)
        try #require(
          response.status == 204, "Writing \(kind.rawValue) \(name) got \(response.status)")
      }

      let stored = ["Document", "Mixed", "WithInfo", "WithResource", "UnknownSize"]
      let sourceSizes = ["Progress": 352, "Mixed": 240, "Peer": 1024]
      for base in stored + ["Progress", "Empty", "Peer"] {
        let name = "._" + base
        let directory = try await bridge.call("MKCOL", base, native)
        try #require(directory.status == 201)
        let begin = try await bridge.call("PUT", name, native, data: Data())
        try #require(begin.status == 201)
        let opened = try await bridge.call("LOCK", name, native)
        let token = try #require(opened["Lock-Token"])
        try #require(try remote(name) == nil)
        if let size = sourceSizes[base] {
          let bytes = checkpointSample(payload: Data(repeating: 77, count: size))
          try await write(name, token: token, data: bytes)
          let pending = try await bridge.call("GET", name, native)
          try #require(pending.status == 200 && pending.data == bytes)
          let partial = try await bridge.call("GET", name, ["Range": "bytes=2-9"])
          try #require(partial.status == 206 && partial.data == bytes[2..<10])
          let listing = try await bridge.call("PROPFIND", "", ["Depth": "1"])
          try #require(
            listing.status == 207 && String(decoding: listing.data, as: UTF8.self).contains(name))
          try #require(try remote(name) == nil)
        }
        if base == "Mixed" {
          let early = try await bridge.call("UNLOCK", name, ["Lock-Token": token])
          try #require(early.status == 204)
        }
        if stored.contains(base) {
          // Even one byte of actual FinderInfo or a nonempty resource
          // must survive, including when the source has a recognized size.
          var bytes: Data
          switch base {
          case "WithInfo", "WithResource":
            bytes = checkpointSample(payload: Data(repeating: 77, count: 368))
            bytes[base == "WithInfo" ? 50 : 4037] = 0x63
          case "UnknownSize":
            bytes = checkpointSample(payload: Data(repeating: 77, count: 1040))
          default:
            bytes = checkpointSample(key: "org.mountly.example")
          }
          if base == "Mixed" {
            // A real attribute may also arrive after the last UNLOCK.
            let saved = try await bridge.call("PUT", name, native, data: bytes)
            try #require(saved.status == 204)
          } else {
            try await write(name, token: token, data: bytes)
          }
          try #require(try remote(name)?.size == Int64(bytes.count))
          try bytes.write(
            to: root.appending(path: base + "-" + kind.rawValue + ".expected"),
            options: .withoutOverwriting)
        }
        if base == "Mixed" { continue }
        let finished = try await bridge.call("UNLOCK", name, ["Lock-Token": token])
        try #require(finished.status == 204)
        if base == "Empty" { try #require(try remote(name)?.size == 0) }
        if base == "Peer" {
          let peer = root.appending(path: "companion-" + kind.rawValue)
          try Data("changes elsewhere".utf8).write(to: peer, options: .withoutOverwriting)
          try server.call(p.url(name), upload: peer)
        }
        if base == "Progress" || base == "Peer" {
          let extra = checkpointSample(
            key: "com.apple.finder.copy.checkpoint#N", payload: Data(repeating: 1, count: 8))
          let final = try await bridge.call("PUT", name, native, data: extra)
          try #require(final.status == (base == "Peer" ? 412 : 204))
          if base == "Progress" {
            let updated = try await bridge.call("GET", name, native)
            try #require(updated.status == 200 && updated.data == extra)
            try #require(try remote(name) == nil)
          }
          let cleanup = try await bridge.call("DELETE", name, native)
          let expected = base == "Peer" ? 412 : 204
          try #require(cleanup.status == expected)
        }
      }
      // Finder often opens and closes a new file twice, then attempts
      // to remove it before filling it. The protected server must not
      // receive a deletion or a recycling command for this probe.
      let reservation = "Created.txt"
      let empty = try await bridge.call("PUT", reservation, native, data: Data())
      try #require(empty.status == 201)
      let original = try #require(try remote(reservation))
      for _ in 0..<2 {
        let open = try await bridge.call("LOCK", reservation, native)
        let token = try #require(open["Lock-Token"])
        let end = try await bridge.call("UNLOCK", reservation, ["Lock-Token": token])
        try #require(end.status == 204)
      }
      let denied = try await bridge.call("DELETE", reservation, native)
      try #require(denied.status == 403 && original.size == 0)
      try #require(try remote(reservation) == original)
      let reopened = try await bridge.call("LOCK", reservation, native)
      let token = try #require(reopened["Lock-Token"])
      try await write(reservation, token: token, data: Data("copied".utf8))
      let closed = try await bridge.call("UNLOCK", reservation, ["Lock-Token": token])
      try #require(closed.status == 204)
      let jobs = try FileManager.default.contentsOfDirectory(
        at: journal.appending(path: p.id.uuidString), includingPropertiesForKeys: nil)
      try #require(jobs.count == 1)
      let job = try PendingUpload(folder: #require(jobs.first))
      try #require(job.path == "._Peer")
      try #require(try job.hasVerifiedPayload())
      let final = checkpointSample(
        key: "com.apple.finder.copy.checkpoint#N", payload: Data(repeating: 1, count: 8))
      try #require(try Data(contentsOf: job.file) == final)
      print("PASS Finder sidecars, late metadata, empty document and external write", kind.rawValue)
    }
  }
#endif
