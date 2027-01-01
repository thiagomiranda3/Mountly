#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// Intervene between WebDAVFS's empty PUT and the first locked flush.
    /// In particular, observe what the copy engine does after a failed close.
    func exerciseNativeConflict(_ kind: Provider, late: Bool, moving: Bool) async throws {
      let name = "Writing.bin"
      let p = try profile(kind, hidden: true, writable: true)
      let account = Account(p, secret: "test-only")
      let folder = root.appending(path: "edit-" + kind.rawValue)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      let input = folder.appending(path: name)
      let peer = root.appending(path: "external-" + kind.rawValue)
      let bytes = Data(repeating: 0x62, count: 131073)
      try bytes.write(to: input, options: .withoutOverwriting)
      try Data("from another Mac".utf8).write(to: peer, options: .withoutOverwriting)
      let state = Mutex((began: false, intervened: false, failure: false, retries: 0))
      try await mounted(
        p,
        observe: { event in
          guard event.path == name else { return }
          switch event.stage {
          case .confirmed where !late && event.provisional,
            .receiving where late && !event.provisional:
            let first = state.withLock { value in
              defer { value.began = true }
              return !value.began
            }
            if first {
              do {
                try Remote(account).call(p.url(name), upload: peer)
                state.withLock { $0.intervened = true }
              } catch { Issue.record(error, "Independent write failed") }
            }
          case .failed:
            #expect(event.localCopyVerified)
            state.withLock { $0.failure = true }
          case .refused:
            state.withLock { $0.retries += 1 }
          default: break
          }
        },
        test: { point, _ in
          let destination = point.appending(path: name, directoryHint: .notDirectory)
          var result: Error?
          do {
            if await FinderCommands.enabled {
              if moving {
                try await FinderCommands.move(input, to: point, under: root)
              } else {
                try await FinderCommands.copy([input], to: point, under: root)
              }
            } else if moving {
              try FileManager.default.moveItem(at: input, to: destination)
            } else {
              try FileManager.default.copyItem(at: input, to: destination)
            }
          } catch { result = error }
          let info = state.withLock { $0 }
          print(
            "CONFLICT", kind.rawValue, late ? "flush" : "open", moving ? "move" : "copy",
            (result as NSError?)?.code ?? 0, "peer",
            info.intervened, "warning", info.failure, "retries", info.retries)
          try #require(info.intervened)
          if late {
            // WebDAVFS may report success to the caller on a failed close.
            // Require the bridge to report the failure independently.
            try #require(info.failure)
          } else {
            #expect(result != nil, "The copy engine must report an open failure")
            #expect(info.retries > 0)
          }
        })
      let present = FileManager.default.fileExists(atPath: input.path)
      print("ORIGINAL", kind.rawValue, "retained", present)
      if present || !moving { try #require(try Data(contentsOf: input) == bytes) }
      if !late && !state.withLock({ $0.failure }) {
        print("PASS Finder refused the open with the local original intact", kind.rawValue)
        return
      }
      let jobs = root.appending(path: "journal/" + p.id.uuidString)
      let files = try FileManager.default.contentsOfDirectory(
        at: jobs, includingPropertiesForKeys: nil)
      try #require(files.count == 1)
      let job = try PendingUpload(folder: #require(files.first))
      try #require(job.path == name)
      try #require(try job.hasVerifiedPayload())
      try #require(try Data(contentsOf: job.file) == bytes)
      // Use the same export that the menu offers after ejection. A move
      // can already have removed its input by the time the app sees this.
      let rescue = root.appending(path: "Recovered-" + kind.rawValue + ".bin")
      try #require(try job.export(to: rescue))
      try #require(try Data(contentsOf: rescue) == bytes)
      #expect(throws: (any Error).self) { try job.export(to: rescue) }
      try #require(try PendingUpload(folder: job.id) == job)
      print("PASS bridge reported a collision and retained the complete local edit", kind.rawValue)
    }

    /// Replay the native create, lock and flush order. The other writer
    /// talks directly to its test server, never through this volume.
    func exerciseContention(_ kind: Provider) async throws {
      let p = try profile(kind, hidden: true, writable: true)
      let account = Account(p, secret: "test-only")
      let logs = root.appending(path: "Failed")
      let storage = try Storage(account)
      let events = Mutex([(String, String)]())
      let client = try await NetworkVolume(storage, logs: logs) { event in
        let action: String
        switch event.stage {
        case .openingBlocked: action = "open"
        case .refused: action = "refused"
        case .failed: action = "failed"
        default: return
        }
        events.withLock { $0.append((event.path, action)) }
      }
      defer { client.stop() }
      func actions(_ path: String) -> [String] {
        events.withLock { $0.filter { $0.0 == path }.map { $0.1 } }
      }
      try await client.checkReadSequence("ready", bytes: Data("ready".utf8))
      let server = Remote(account)
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      let other = root.appending(path: "peer-" + kind.rawValue)
      try Data("from peer".utf8).write(to: other, options: .withoutOverwriting)
      func replace(_ name: String) throws {
        try server.call(p.url(name), upload: other)
      }
      func lock(_ name: String) async throws -> String {
        let result = try await client.call("LOCK", name, native)
        try #require(result.status == 200)
        return try #require(result["Lock-Token"])
      }
      func unlock(_ name: String, _ token: String) async throws {
        let result = try await client.call("UNLOCK", name, ["Lock-Token": token])
        try #require(result.status == 204)
      }
      func flush(_ name: String, _ token: String, _ data: Data) async throws -> Int {
        var fields = native
        fields["If"] = "(" + token + ")"
        return try await client.call("PUT", name, fields, data: data).status
      }
      func create(_ name: String) async throws {
        let result = try await client.call("PUT", name, native, data: Data())
        try #require(result.status == 201, "Unexpected creation status \(result.status) on \(kind)")
      }

      try replace("occupied")
      let raced = try await client.call("PUT", "occupied", native, data: Data())
      try #require(raced.status == 412)

      // A closed empty document is a real user file. Its next save is
      // an ordinary replacement and keeps the regular recovery name.
      try await create("document")
      let openEmpty = try await lock("document")
      try await unlock("document", openEmpty)
      let saved = try await lock("document")
      let status = try await flush("document", saved, Data("saved".utf8))
      try #require(status == 204)
      try await unlock("document", saved)

      for method in ["MOVE", "DELETE"] {
        let path = "unlocked-" + method
        try await create(path)
        let token = try await lock(path)
        try await unlock(path, token)
        try replace(path)
        var fields = native
        if method == "MOVE" {
          fields["Destination"] = client.root.appending(path: "renamed").absoluteString
        }
        let cleanup = try await client.call(method, path, fields)
        // With explicit deletion protection these transports refuse all
        // deletes before attempting any remote verification. The verifier
        // still reads the peer's exact bytes independently after ejection.
        let blocked = method == "DELETE" && p.protectFinderDeletes == true && kind.usesRename
        let refusal = blocked ? 403 : 412
        try #require(cleanup.status == refusal)
        print("PASS Finder refused stale operation after unlock", kind.rawValue, method, refusal)
      }
      var expected = [String: Data]()

      // macOS renames the temporary while still holding its lock. It may
      // finish writing after it has released the same lock on the new name.
      let source = "moved-from"
      let destination = "moved-to"
      try await create(source)
      let held = try await lock(source)
      let firstEdit = Data("from here".utf8)
      let initialWrite = try await flush(source, held, firstEdit)
      try #require(initialWrite == 204)
      var fields = native
      fields["Destination"] = client.root.appending(path: destination).absoluteString
      fields["If"] = "(" + held + ")"
      let before = await storage.statistics()
      let moved = try await client.call("MOVE", source, fields)
      let after = await storage.statistics()
      try #require(moved.status == 201)
      print(
        "MOVE", kind.rawValue, "requests", after.requests - before.requests, "bytes",
        after.bytes - before.bytes)
      let wrongName = try await client.call("UNLOCK", source, ["Lock-Token": held])
      try #require(wrongName.status == 423)
      try await unlock(destination, held)
      let nextEdit = Data("next edit".utf8)
      let lastWrite = try await client.call("PUT", destination, native, data: nextEdit)
      try #require(lastWrite.status == 204)
      try await client.checkReadSequence(destination, bytes: nextEdit)
      try replace(source)
      let oldWrite = try await client.call("PUT", source, native, data: firstEdit)
      try #require(oldWrite.status == 412)
      try replace(destination)
      let savedEdit = Data("another edit offline".utf8)
      let contested = try await client.call("PUT", destination, native, data: savedEdit)
      try #require(contested.status == 412)
      expected[destination] = savedEdit
      print(
        "PASS Finder moved open file, flushed after unlock and protected both peer edits",
        kind.rawValue)

      // An editor may only acquire its exclusive lock after the user
      // finishes typing. A new directory listing cannot approve a different
      // version of the document that was originally read.
      let reviewed = "changed-since-read"
      let initial = root.appending(path: "read-" + kind.rawValue)
      let original = Data("from here".utf8)
      try original.write(to: initial, options: .withoutOverwriting)
      try server.call(p.url(reviewed), upload: initial)
      _ = try await storage.resolvedItem(reviewed, fresh: true)
      let received = try await client.call("GET", reviewed, native)
      try #require(received.status == 200 && received.data == original)
      try replace(reviewed)
      let newer = try await client.call("PROPFIND", reviewed, native)
      try #require(newer.status == 207)
      let lateOpen = try await client.call("LOCK", reviewed, native)
      if lateOpen.status == 200, let token = lateOpen["Lock-Token"] {
        try await unlock(reviewed, token)
      }
      print("AFTER READ", kind.rawValue, lateOpen.status)
      try #require(lateOpen.status == 412)
      #expect(actions(reviewed) == ["refused"])
      let afterRefusal = try await client.call("DELETE", reviewed, native)
      try #require(afterRefusal.status == 412)
      let unbound = "without-lock"
      try server.call(p.url(unbound), upload: initial)
      _ = try await storage.resolvedItem(unbound, fresh: true)
      let lastRead = try await client.call("GET", unbound, native)
      try #require(lastRead.status == 200 && lastRead.data == original)
      try replace(unbound)
      _ = try await storage.resolvedItem(unbound, fresh: true)
      let personal = Data("unlocked save".utf8)
      let unsafe = try await client.call("PUT", unbound, native, data: personal)
      try #require(unsafe.status == 412)
      #expect(actions(unbound) == ["failed"])
      let cleanup = try await client.call("DELETE", unbound, native)
      try #require(cleanup.status == 412)
      expected[unbound] = personal
      print("PASS Finder blocked cleanup and retained an unbound save", kind.rawValue)

      let stable = "reviewed-update"
      try server.call(p.url(stable), upload: initial)
      _ = try await storage.resolvedItem(stable, fresh: true)
      // A preview can reopen for editing before completing its GET.
      // Refuse the early lock with no upload warning or cleanup, then
      // require a full read before allowing the two actual edits below.
      var prefix = native
      prefix["Range"] = "bytes=0-2"
      let part = try await client.call("GET", stable, prefix)
      try #require(part.status == 206 && part.data == original.prefix(3))
      let early = try await client.call("LOCK", stable, native)
      try #require(early.status == 412 && early["Lock-Token"] == nil)
      #expect(actions(stable) == ["open"])
      let cleanupAfterPreview = try await client.call("DELETE", stable, native)
      try #require(cleanupAfterPreview.status == 412)
      let repeated = try await client.call("LOCK", stable, native)
      try #require(repeated.status == 412 && repeated["Lock-Token"] == nil)
      #expect(actions(stable) == ["open", "open"])
      try #require(try server.call(p.url(stable)) == original)
      let full = try await client.call("GET", stable, native)
      try #require(full.status == 200 && full.data == original)
      var range = native
      range["Range"] = "bytes=4-8"
      let preview = try await client.call("GET", stable, range)
      try #require(preview.status == 206 && preview.data == original.suffix(5))
      let preOpen = await storage.statistics()
      let heldForEdit = try await lock(stable)
      let postOpen = await storage.statistics()
      let downloaded = postOpen.bytes - preOpen.bytes
      print("OPEN", kind.rawValue, "full and tail", downloaded, "bytes")
      #expect(downloaded == original.count)
      let one = try await flush(stable, heldForEdit, Data("first edit".utf8))
      try #require(one == 204)
      try await unlock(stable, heldForEdit)
      let reopened = try await lock(stable)
      let two = try await flush(stable, reopened, Data("second edit".utf8))
      try #require(two == 204)
      try await unlock(stable, reopened)
      #expect(actions(stable) == ["open", "open"])
      print(
        "PASS Finder partial preview blocked, stale open warned and two reviewed saves",
        kind.rawValue)

      // An equally long peer edit after a partial preview can have the
      // same timestamp on FTP and SFTP. A later full GET must not erase
      // the proof of the earlier bytes that reached this Mac.
      let swapped = "peer-after-preview"
      try server.call(p.url(swapped), upload: initial)
      _ = try await storage.resolvedItem(swapped, fresh: true)
      prefix["Range"] = "bytes=0-6"
      let earlier = try await client.call("GET", swapped, prefix)
      try #require(earlier.status == 206 && earlier.data == original.prefix(7))
      let interrupted = try await client.call("LOCK", swapped, native)
      try #require(interrupted.status == 412 && interrupted["Lock-Token"] == nil)
      try replace(swapped)
      _ = try await storage.resolvedItem(swapped, fresh: true)
      let later = try await client.call("GET", swapped, native)
      try #require(later.status == 200 && later.data == Data("from peer".utf8))
      let rejected = try await client.call("LOCK", swapped, native)
      try #require(rejected.status == 412 && rejected["Lock-Token"] == nil)
      #expect(actions(swapped) == ["open", "refused"])
      let undo = try await client.call("DELETE", swapped, native)
      try #require(undo.status == 412)
      try #require(try server.call(p.url(swapped)) == later.data)
      print("PASS Finder preserved the peer edit after an incomplete preview", kind.rawValue)

      // If the server removed a document after a read, even an unbound
      // final flush must not silently recreate it at the same path.
      let gone = "gone-since-read"
      try server.call(p.url(gone), upload: initial)
      let info = try await storage.resolvedItem(gone, fresh: true)
      let openedGone = try await client.call("GET", gone, native)
      try #require(openedGone.status == 200 && openedGone.data == original)
      try server.delete(gone, entry: #require(info.1))
      let missing = try await storage.resolvedItem(gone, fresh: true)
      try #require(missing.1 == nil)
      let recover = Data("removed during edit".utf8)
      let lateSave = try await client.call("PUT", gone, native, data: recover)
      try #require(lateSave.status == 412)
      expected[gone] = recover

      // A late native flush may lack an If header. Prime the cache with
      // the *other* Mac's version to ensure the old observation still wins.
      let late = "after-close"
      try await create(late)
      let opened = try await lock(late)
      try await unlock(late, opened)
      try replace(late)
      let fresh = try await storage.resolvedItem(late, fresh: true)
      try #require(fresh.1?.size == 9)
      let extra = Data("local change after close".utf8)
      let failedLate = try await client.call("PUT", late, native, data: extra)
      try #require(failedLate.status == 412)
      let cleanupLate = try await client.call("DELETE", late, native)
      try #require(cleanupLate.status == 412)
      expected[late] = extra
      for path in ["before-lock", "during-lock", "existing", "removed", "second-flush", "woke-up"] {
        if path == "existing" {
          let opened = root.appending(path: "prior-" + kind.rawValue)
          try Data("from here".utf8).write(to: opened, options: .withoutOverwriting)
          try server.call(p.url(path), upload: opened)
        } else {
          try await create(path)
        }
        if path == "before-lock" {
          try replace(path)
          let open = try await client.call("LOCK", path, native)
          try #require(open.status == 412)
          let cleanup = try await client.call("DELETE", path, native)
          try #require(cleanup.status == 412)
          print("PASS Finder refused stale open and cleanup", kind.rawValue)
          continue
        }
        let token = try await lock(path)
        if path == "during-lock" || path == "existing" { try replace(path) }
        if path == "removed" {
          let current = try #require(try server.list("").first { $0.name == path })
          try server.delete(path, entry: current)
        }
        if path == "second-flush" {
          let first = try await flush(path, token, Data("from here".utf8))
          try #require(first == 204)
          try replace(path)
        }
        if path == "woke-up" { storage.resetSession() }
        let bytes = Data(("my edit " + path).utf8)
        expected[path] = bytes
        let failed = try await flush(path, token, bytes)
        try #require(!(200..<300).contains(failed), "Unexpected replacement \(kind) \(path)")
        let repeatStatus = try await flush(path, token, bytes)
        try #require(!(200..<300).contains(repeatStatus))
        try await unlock(path, token)
        print("PASS Finder conflict", kind.rawValue, path, failed, repeatStatus)
      }
      let files = try FileManager.default.contentsOfDirectory(
        at: logs.appending(path: p.id.uuidString), includingPropertiesForKeys: nil)
      let paths = try files.map { try PendingUpload(folder: $0).path }.sorted()
      print("PENDING", kind.rawValue, paths)
      try #require(paths == expected.keys.sorted())
      for file in files {
        let record = try PendingUpload(folder: file)
        let removed = expected.removeValue(forKey: record.path)
        let bytes = try #require(removed)
        try #require(try record.hasVerifiedPayload())
        try #require(try Data(contentsOf: record.file) == bytes)
      }
      try #require(expected.isEmpty)
      print("PASS Finder retained edits", kind.rawValue, files.count)
    }
  }
#endif
