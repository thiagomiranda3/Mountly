#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// Reproduce the native PUT / LOCK / flush / UNLOCK sequence. An
    /// independent connection to the server can bypass this Mac's locks.
    func exercisePackageRaces(_ kind: Provider) async throws {
      let profile = try profile(kind, hidden: true, writable: true)
      let logs = root.appending(path: "journal")
      let account = Account(profile, secret: "test-only")
      let storage = try Storage(account)
      let reported = Mutex([String]())
      let client = try await NetworkVolume(storage, logs: logs) { event in
        if case .confirmed = event.stage, !event.provisional {
          reported.withLock { $0.append(event.path) }
        }
      }
      defer { client.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      let peer = root.appending(path: "Other-" + kind.rawValue)
      let external = Data("peer".utf8)
      try external.write(to: peer, options: .withoutOverwriting)
      let items = [("TXT.rtf", Data("ours".utf8)), ("Empty.txt", Data())]
      var pending = [String: Data]()
      let cases = [
        "added", "changed", "occupied", "locked", "nested", "wake", "late", "during", "after",
        "ready",
      ]
      for item in cases {
        let wrapper = "(A Document Being Saved By Mountly \(item))"
        let target = item + ".rtfd"
        let temp = wrapper.appendingRemote(target)
        for path in [wrapper, temp] {
          let made = try await client.call("MKCOL", path, native)
          try #require(made.status == 201, "\(kind) \(path)")
        }
        var active: String?
        for (name, bytes) in items {
          let path = temp.appendingRemote(name)
          let created = try await client.call("PUT", path, native, data: Data())
          try #require(created.status == 201)
          let opened = try await client.call("LOCK", path, native)
          let token = try #require(opened["Lock-Token"])
          if !bytes.isEmpty {
            var h = native
            h["If"] = "(" + token + ")"
            let sent = try await client.call("PUT", path, h, data: bytes)
            try #require(sent.status == 204)
          }
          if item == "locked" && name == "Empty.txt" {
            active = token
          } else {
            let closed = try await client.call("UNLOCK", path, ["Lock-Token": token])
            try #require(closed.status == 204, "\(kind) \(path) returned \(closed.status)")
          }
          if item != "ready" { pending[target.appendingRemote(name)] = bytes }
        }
        let externalDidRun = Mutex(false)
        let remote = Remote(account)
        switch item {
        case "added":
          try remote.call(profile.url(temp.appendingRemote("Peer.txt")), upload: peer)
        case "changed":
          try remote.call(profile.url(temp.appendingRemote("TXT.rtf")), upload: peer)
        case "occupied":
          try remote.mkdir(target)
          try remote.call(profile.url(target.appendingRemote("Peer.txt")), upload: peer)
          try remote.call(profile.url("._" + target), upload: peer)
        case "nested":
          let nested = try await client.call("MKCOL", temp.appendingRemote("Sub"), native)
          try #require(nested.status == 403)
        case "wake":
          storage.resetSession()
        case "late", "during", "after":
          try await storage.observeWriteStages { stage in
            guard stage == (item == "during" ? "packageReadBack" : "packageRenamed") else { return }
            if item != "after" {
              let child = item == "late" ? "TXT.rtf" : "Peer.txt"
              do {
                try Remote(account).call(
                  profile.url(target.appendingRemote(child)), upload: peer)
              } catch {
                Issue.record(error)
                return
              }
            } else {
              storage.resetSession()
            }
            externalDidRun.withLock { $0 = true }
          }
        default: break
        }
        var h = native
        h["Destination"] = client.root.appending(path: target).absoluteString
        let moved = try await client.call("MOVE", temp, h)
        try await storage.observeWriteStages { _ in }
        print("RTFD RACE", kind.rawValue, item, moved.status)
        if item == "ready" {
          try #require(moved.status == 201)
          continue
        }
        try #require(moved.status >= 400)
        if ["late", "during", "after"].contains(item) {
          try #require(externalDidRun.withLock { $0 })
        }
        if let active {
          let unlock = try await client.call(
            "UNLOCK", temp.appendingRemote("Empty.txt"), ["Lock-Token": active])
          #expect(unlock.status == 204)
        }
        storage.resetSession()
        let retry = try await client.call("MOVE", temp, h)
        #expect(retry.status >= 400)
        for path in [
          temp + "/TXT.rtf", temp + "/Peer.txt", temp, wrapper,
          target + "/TXT.rtf", target + "/Peer.txt", target, "._" + target,
        ] {
          let result = try await client.call("DELETE", path, native)
          #expect(result.status >= 400, "cleanup \(path)")
        }
      }
      client.stop()
      #expect(reported.withLock { $0 } == ["ready.rtfd"])
      let directory = logs.appending(path: profile.id.uuidString)
      let folders = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
      let local = try await LocalCopyFolder.inspect(root)
      var packages = Set(
        ["added", "changed", "occupied", "late", "during", "after"].map { $0 + ".rtfd" })
      for folder in folders {
        let job = try PendingUpload(folder: folder)
        if let title = job.packageDestination {
          let found = packages.remove(title)
          try #require(found != nil)
          let output = root.appending(
            path: "Package-\(kind.rawValue)-\(title)", directoryHint: .isDirectory)
          try job.exportPackage(to: output, in: local)
          for (leaf, bytes) in items {
            #expect(try Data(contentsOf: output.appending(path: leaf)) == bytes)
          }
          print("RTFD RECOVERED", kind.rawValue, title)
        }
        let name = try #require(job.documentDestination)
        let data = pending.removeValue(forKey: name)
        let original = try #require(data)
        let path = root.appending(
          path: "Recovered-\(kind.rawValue)-" + name.replacing("/", with: "-"))
        try #require(try job.export(to: path))
        #expect(try Data(contentsOf: path) == original)
      }
      #expect(pending.isEmpty)
      #expect(packages.isEmpty)
    }
  }
#endif
