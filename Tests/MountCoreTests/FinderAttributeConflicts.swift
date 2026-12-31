#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    /// Raw WebDAVFS with an independent client intervening *after* the
    /// publication of the data fork and before retirement of the attributes.
    func exerciseAttributeConflicts(_ kind: Provider) async throws {
      let p = try profile(kind, hidden: true, writable: true)
      let account = Account(p, secret: "test-only")
      let storage = try Storage(account)
      let reports = Mutex([String]())
      let logs = root.appending(path: "journal")
      let client = try await NetworkVolume(storage, logs: logs) { event in
        if case .saveAttributesFailed = event.stage { reports.withLock { $0.append(event.path) } }
      }
      defer { client.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      let remote = Remote(account)
      let body = Data("Original".utf8)
      let edit = Data("New text".utf8)
      let changed = Data("External".utf8)
      let input = root.appending(path: "Attributes-" + kind.rawValue)
      let appleDouble = checkpointSample(key: "org.mountly.fixture", payload: Data([7, 42, 5]))
      try appleDouble.write(to: input, options: .withoutOverwriting)
      var modified = appleDouble
      modified[50] ^= 1
      let update = root.appending(path: "External-" + kind.rawValue)
      try modified.write(to: update, options: .withoutOverwriting)
      let peer = root.appending(path: "Peer-" + kind.rawValue)
      try changed.write(to: peer, options: .withoutOverwriting)
      let cases = [
        "sidecar", "arrived", "ordinary", "document", "backup", "replay", "closed",
        "reopened", "fresh", "conditional", "session",
      ]
      for test in cases {
        let name = test + "/Document.txt"
        let attributes = test + "/._Document.txt"
        let stage = name + ".sb-deadbeef-ZZ0123"
        if !["arrived", "ordinary", "fresh"].contains(test) {
          try remote.call(p.url(attributes), upload: input)
        }
        if test != "fresh" {
          let initial = try await client.call("GET", name, native)
          try #require(initial.status == 200 && initial.data == body)
        }
        let create = try await client.call("PUT", stage, native, data: Data())
        try #require(create.status == 201)
        let lock = try await client.call("LOCK", stage, native)
        let token = try #require(lock["Lock-Token"])
        var headers = native
        headers["If"] = "(" + token + ")"
        let upload = try await client.call("PUT", stage, headers, data: edit)
        try #require(upload.status == 204)
        headers["Destination"] = client.root.appending(path: name).absoluteString
        let move = try await client.call("MOVE", stage, headers)
        try #require(move.status == 201)
        let backups = try remote.list(test).filter { $0.name.hasPrefix("Mountly-backup-") }
        try #require(backups.count == (test == "fresh" ? 0 : 1))
        var deletion = native
        var activeToken = token
        switch test {
        case "sidecar", "arrived", "fresh", "conditional":
          if test == "conditional" { deletion["If-Match"] = "*" }
          try remote.call(p.url(attributes), upload: update)
        case "document": try remote.call(p.url(name), upload: peer)
        case "backup":
          let backup = try #require(backups.first)
          try remote.call(p.url(test.appendingRemote(backup.name)), upload: peer)
        case "replay":
          let first = try await client.call("DELETE", attributes, native)
          try #require(first.status == 204)
          try remote.call(p.url(attributes), upload: update)
        case "closed", "reopened":
          let close = try await client.call("UNLOCK", name, ["Lock-Token": token])
          try #require(close.status == 204)
          if test == "reopened" {
            let opened = try await client.call("LOCK", name, native)
            activeToken = try #require(opened["Lock-Token"])
          }
          try remote.call(p.url(attributes), upload: update)
        case "session": storage.resetSession()
        default: break
        }
        let refusal = try await client.call("DELETE", attributes, deletion)
        print("ATTRIBUTE REFUSAL", kind.rawValue, test, refusal.status)
        #expect(refusal.status >= 400)
        if test != "closed" {
          let close = try await client.call("UNLOCK", name, ["Lock-Token": activeToken])
          #expect(close.status == 204)
        }
      }
      #expect(reports.withLock { $0 } == cases.map { $0 + "/Document.txt" })
      #expect(try !Journal.hasPending(p.id, base: logs))
    }
  }
#endif
