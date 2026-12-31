#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  private struct SaveTrace: Sendable {
    var failures = Set<String>()
    var published = Set<String>()
    var cleanup = [String]()
  }

  extension FinderRoundTrip {
    /// Deliver an entire temporary file, then intervene before publication.
    /// No native retry may delete a peer's changes, even with Finder
    /// protection disabled. Check the ordinary export after closing the bridge.
    func exerciseInterruptedDocument(_ kind: Provider) async throws {
      let p = try profile(kind, hidden: true, writable: true)
      let logs = root.appending(path: "journal")
      let account = Account(p, secret: "test-only")
      let storage = try Storage(account)
      let trace = Mutex(SaveTrace())
      let client = try await NetworkVolume(storage, logs: logs) { event in
        switch event.stage {
        case .failed where event.localCopyVerified:
          _ = trace.withLock { $0.failures.insert(event.path) }
        case .confirmed where !event.provisional:
          _ = trace.withLock { $0.published.insert(event.path) }
        case .saveFolderFailed:
          trace.withLock { $0.cleanup.append(event.path) }
        default: break
        }
      }
      defer { client.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      let peer = root.appending(path: "peer-stage-" + kind.rawValue)
      let external = Data(repeating: 0x57, count: 131073)
      try external.write(to: peer, options: .withoutOverwriting)
      func stage(_ path: String, data: Data) async throws {
        let start = try await client.call("PUT", path, native, data: Data())
        try #require(start.status == 201)
        let opened = try await client.call("LOCK", path, native)
        let token = try #require(opened["Lock-Token"])
        var h = native
        h["If"] = "(" + token + ")"
        let sent = try await client.call("PUT", path, h, data: data)
        try #require(sent.status == 204)
        let closed = try await client.call("UNLOCK", path, ["Lock-Token": token])
        try #require(closed.status == 204)
        try #require(!trace.withLock { $0.published.contains(path) })
      }

      func publish(_ source: String, _ name: String, overwrite: Bool = true) async throws -> Int {
        var h = native
        if !overwrite { h["Overwrite"] = "F" }
        h["Destination"] = client.root.appending(path: name).absoluteString
        return try await client.call("MOVE", source, h).status
      }

      // AppKit cleanup racing another client adding a document.
      let folder = "(A Document Being Saved By Example)"
      let created = try await client.call("MKCOL", folder, native)
      try #require(created.status == 201)
      // A second client can arrive before AppKit has published its
      // first document. The scratch directory is never a deletion grant.
      let early = folder.appendingRemote("Before.bin")
      try Remote(account).call(p.url(early), upload: peer)
      let unfinished = try await client.call("DELETE", early, native)
      #expect(unfinished.status == 403)
      // Use a separate name. A rejected move installs its own veto,
      // which would otherwise conceal an unsafe cleanup path.
      let foreign = folder.appendingRemote("Move.bin")
      try Remote(account).call(p.url(foreign), upload: peer)
      let stolen = try await publish(foreign, "Move.bin")
      #expect(stolen == 403)
      let saved = "Saved.txt"
      let old = folder.appendingRemote(saved)
      try await stage(old, data: Data("Saved copy".utf8))
      let complete = try await publish(old, saved)
      try #require(complete == 201)
      try Remote(account).call(p.url(folder.appendingRemote("Peer.bin")), upload: peer)
      // Native cleanup can enumerate and try to delete the child before
      // removing the folder. This must fail even with protection disabled.
      let child = try await client.call("DELETE", folder.appendingRemote("Peer.bin"), native)
      #expect(child.status == 403)
      let blocked = try await client.call("DELETE", folder, native)
      #expect(blocked.status == 403)
      let again = try await client.call("DELETE", folder, native)
      #expect(again.status == 403)
      #expect(trace.withLock { $0.cleanup == [folder] })
      // A new connection can no longer retire the folder. It must
      // retain the veto on late cleanup of a peer's file and its parent.
      storage.resetSession()
      let reverse = try await publish(saved, folder.appendingRemote("Restore.bin"))
      #expect(reverse >= 400)
      let afterWake = try await client.call("DELETE", folder.appendingRemote("Peer.bin"), native)
      let oldFolder = try await client.call("DELETE", folder, native)
      print("APPKIT CLEANUP", kind.rawValue, unfinished.status, afterWake.status, oldFolder.status)
      #expect(afterWake.status == 403)
      #expect(oldFolder.status == 403)

      // The reader can replay part of a document it already downloaded.
      // Check the complete body and the replay against one publication proof.
      for target in ["replay.txt", "empty.txt"] {
        let original = target == "empty.txt" ? Data() : Data("first version".utf8)
        let read = try await client.call("GET", target, native)
        try #require(read.status == 200 && read.data == original)
        if !original.isEmpty {
          var tail = native
          tail["Range"] = "bytes=8-12"
          let replay = try await client.call("GET", target, tail)
          try #require(replay.status == 206 && replay.data == original.suffix(5))
        }
        for revision in ["first", "second"] {
          let name = target + ".sb-a5566789-" + (revision == "first" ? "Edit01" : "Edit02")
          try await stage(name, data: Data((revision + " edit of " + target).utf8))
          let status = try await publish(name, target)
          print("DOCUMENT VERSION", kind.rawValue, target, revision, status)
          try #require(status == 201)
        }
      }
      var expected = [String: Data]()
      // The native empty save uses no second PUT. Hold the temp lock
      // through MOVE as Foundation does, or close first as AppKit does.
      let zeroCases = ["zero-locked", "zero-stage", "zero-target", "zero-token"]
      for test in zeroCases {
        let target = test + ".txt"
        let temp = target + ".sb-12345678-Abc012"
        let original = try await client.call("GET", target, native)
        try #require(original.status == 200 && original.data == Data("Original".utf8))
        let created = try await client.call("PUT", temp, native, data: Data())
        try #require(created.status == 201)
        let held = try await client.call("LOCK", temp, native)
        let token = try #require(held["Lock-Token"])
        let closed = test == "zero-stage"
        if closed {
          let close = try await client.call("UNLOCK", temp, ["Lock-Token": token])
          try #require(close.status == 204)
        }
        var heldByPeer: String?
        if test == "zero-locked" {
          let other = try await client.call("LOCK", target, ["User-Agent": "Other/1.0"])
          let key = try #require(other["Lock-Token"])
          heldByPeer = key
        } else if test == "zero-stage" {
          try Remote(account).call(p.url(temp), upload: peer)
        } else if test == "zero-target" {
          let peerWrite = root.appending(path: "New-original-" + kind.rawValue)
          try Data("Modified".utf8).write(to: peerWrite, options: .withoutOverwriting)
          try Remote(account).call(p.url(target), upload: peerWrite)
        }
        var headers = native
        if !closed && test != "zero-token" { headers["If"] = "(" + token + ")" }
        headers["Destination"] = client.root.appending(path: target).absoluteString
        let reply = try await client.call("MOVE", temp, headers)
        print("EMPTY INTERRUPTION", kind.rawValue, test, reply.status)
        #expect(reply.status >= 400)
        if !closed {
          let close = try await client.call("UNLOCK", temp, ["Lock-Token": token])
          #expect(close.status == 204)
        }
        if let heldByPeer {
          let close = try await client.call("UNLOCK", target, ["Lock-Token": heldByPeer])
          #expect(close.status == 204)
        }
        let cleanup = try await client.call("DELETE", temp, native)
        #expect(cleanup.status >= 400)
        let reverse = try await publish(target, temp + ".other")
        #expect(reverse >= 400)
        expected[target] = Data()
      }
      let edits = ["stage", "stop", "locked", "busy", "exclusive", "token", "wake"]
      for (index, test) in edits.enumerated() {
        let target = test + ".txt"
        let temp = target + ".sb-12345678-abc123"
        let edit = Data(repeating: UInt8(index + 1), count: external.count)
        expected[target] = edit
        let read = try await client.call("GET", target, native)
        try #require(read.status == 200 && read.data == Data("Original".utf8))
        try await stage(temp, data: edit)
        if test == "stop" { continue }
        var lock: String?
        if test == "stage" {
          // Same length, potentially identical time and DAV validator.
          try Remote(account).call(p.url(temp), upload: peer)
        } else if test == "wake" {
          storage.resetSession()
        } else if test == "token" {
          // The client reopened its stage but the MOVE omitted its lock token.
          let held = try await client.call("LOCK", temp, native)
          let token = try #require(held["Lock-Token"])
          lock = token
        } else if test != "exclusive" {
          // A conflicting client can hold a DAV lock while the bridge
          // is still verifying the original, before a file is pinned.
          let headers = test == "busy" ? ["User-Agent": "Other/1.0"] : native
          let held = try await client.call("LOCK", target, headers)
          let token = try #require(held["Lock-Token"])
          lock = token
        }
        let refused = try await publish(temp, target, overwrite: test != "exclusive")
        print("DOCUMENT INTERRUPTION", kind.rawValue, test, refused)
        #expect(refused >= 400)
        if let lock {
          let path = test == "token" ? temp : target
          let close = try await client.call("UNLOCK", path, ["Lock-Token": lock])
          #expect(close.status == 204)
        }
        let cleanup = try await client.call("DELETE", temp, native)
        #expect(cleanup.status >= 400)
        let reverse = try await publish(target, temp + ".other")
        #expect(reverse >= 400)
      }
      client.stop()
      let observed = trace.withLock { $0 }
      #expect(observed.published == [saved, "replay.txt", "empty.txt"])
      #expect(
        observed.failures
          == Set(
            edits.filter { $0 != "stop" }.map { $0 + ".txt" }
              + zeroCases.map { $0 + ".txt" }))
      let directory = logs.appending(path: p.id.uuidString)
      let folders = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
      for folder in folders {
        let job = try PendingUpload(folder: folder)
        let name = try #require(job.documentDestination)
        let original = expected.removeValue(forKey: name)
        let bytes = try #require(original)
        let exported = root.appending(path: "Restored-\(kind.rawValue)-\(name)")
        try #require(try job.export(to: exported))
        #expect(try Data(contentsOf: exported) == bytes)
      }
      #expect(expected.isEmpty)
    }
  }
#endif
