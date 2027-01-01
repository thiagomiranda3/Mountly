#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    // A disposable process exits with an open descriptor on our own
    // test mount. Never signal Finder, a system helper or an editor.
    private func interrupt(_ source: URL, target: URL, count: Int) async throws {
      try #require(source.path.hasPrefix(root.path + "/"))
      try #require(target.path.hasPrefix(root.appending(path: "Volumes").path + "/"))
      let code = """
        import os, sys
        source, target, count = sys.argv[1:]
        saved = os.open(source, os.O_RDONLY | os.O_NOFOLLOW)
        out = os.open(target, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        os.close(out)
        out = os.open(target, os.O_WRONLY | os.O_NOFOLLOW)
        if int(count):
            payload = os.read(saved, int(count))
            if len(payload) != int(count) or os.write(out, payload) != int(count):
                raise RuntimeError('short write by fixture')
        os._exit(71)
        """
      let result: Int32 = try await withCheckedThrowingContinuation { continuation in
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-I", "-c", code, source.path, target.path, String(count)]
        child.terminationHandler = { process in
          continuation.resume(returning: process.terminationStatus)
        }
        do { try child.run() } catch { continuation.resume(throwing: error) }
      }
      try #require(result == 71)
    }

    func interruptedCopy() async throws {
      let native = await FinderCommands.enabled
      let all = Data(repeating: 0x47, count: 3_145_733)
      let data = Data("another Mac".utf8)
      let peer = root.appending(path: "Writer.bin")
      try data.write(to: peer, options: .withoutOverwriting)
      let names = ["Before.bin", "Prefix.bin", "Peer.bin"]
      for name in names {
        try all.write(to: root.appending(path: name), options: .withoutOverwriting)
      }
      for kind in fixtureProviders {
        var profile = try profile(kind, hidden: true, writable: true)
        profile.protectFinderDeletes = true
        let p = profile
        let remote = Remote(Account(p, secret: "test-only"))
        let events = Mutex<[UploadEvent]>([])
        func take(_ path: String) -> [Receipt] {
          events.withLock { current in
            defer { current.removeAll(keepingCapacity: true) }
            return current.filter { $0.path == path }.compactMap(Receipt.init)
          }
        }
        let observe: @Sendable (UploadEvent) -> Void = { event in
          events.withLock { $0.append(event) }
        }
        var sizes = Dictionary(uniqueKeysWithValues: names.map { ($0, Int64(all.count)) })
        sizes["Empty.bin"] = 0
        let audit = FinderCopyAudit(expected: sizes)
        try await Self.mounted(p, root: root, observe: observe, audit: audit) { point, _ in
          let empty = point.appending(path: "Empty.bin")
          try Data().write(to: empty, options: .withoutOverwriting)
          #expect(take("Empty.bin") == [.reserved])
          #expect(audit.item("Empty.bin")?.complete == true)
          for name in names {
            let path = point.appending(path: name)
            let original = root.appending(path: name)
            let count = name == "Prefix.bin" ? 131073 : 0
            try await interrupt(original, target: path, count: count)
            let receipt = try remote.call(p.url(name))
            try #require(receipt == all.prefix(count))
            #expect(
              take(name) == (count == 0 ? [.reserved] : [.reserved, .received(Int64(count))]))
            let sample = try #require(audit.item(name))
            #expect(!sample.complete)
            if name != "Peer.bin" {
              print(
                "COPY interrupted", kind.rawValue, count, "of", all.count,
                sample.history.joined(separator: ", "))
            }
            let stale = name == "Peer.bin"
            if stale { try remote.call(p.url(name), upload: peer) }
            let expected = stale ? data : receipt
            if native {
              let refused = try await FinderCommands.copyOnConflict(
                original, to: point, replacing: false, under: root)
              try #require(refused != 0)
              #expect(take(name).isEmpty)
              try #require(try remote.call(p.url(name)) == expected)
              let status = try await FinderCommands.copyOnConflict(
                original, to: point, replacing: true, under: root)
              let mayReplace = kind.web && !stale
              let outcomes = take(name)
              #expect((status == 0) == mayReplace)
              #expect(audit.item(name)?.complete == mayReplace)
              if mayReplace {
                #expect(outcomes == [.retained(name), .reserved, .received(Int64(all.count))])
              } else {
                #expect(outcomes == (kind.web ? [.changed] : [.blocked]))
              }
              let destination = try remote.call(p.url(name))
              try #require(destination == (mayReplace ? all : expected))
            } else {
              do {
                try FileManager.default.copyItem(at: original, to: path)
                Issue.record("Expected a name conflict")
              } catch let error as CocoaError where error.code == .fileWriteFileExists {}
              #expect(take(name).isEmpty)
              try #require(try remote.call(p.url(name)) == expected)
            }
            try #require(try Data(contentsOf: original) == all)
          }
          try #require(try remote.call(p.url("Empty.bin")).isEmpty)
        }
        try await visiblePaste(p, peer: peer, observe: observe)
        let paste = events.withLock {
          $0.filter { $0.path == "Paste.bin" }.compactMap(Receipt.init)
        }
        #expect(paste == [.reserved, .received(9)])
        #expect(take("PastePeer.bin") == [.reserved, .refused])
        #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
        print("PASS exit before content, after prefix, peer change and retry", kind.rawValue)
      }
    }

    /// Replay the two depth-zero Finder probes seen in a visible paste.
    /// The first is between locks, unlike the interrupted child above.
    private func visiblePaste(
      _ profile: Profile, peer: URL, observe: @escaping @Sendable (UploadEvent) -> Void
    ) async throws {
      let account = Account(profile, secret: "test-only")
      let server = Remote(account)
      let client = try await NetworkVolume(
        Storage(account), logs: root.appending(path: "journal"), events: observe)
      defer { client.stop() }
      var mac = ["User-Agent": "WebDAVFS/3.0.0"]
      mac["Depth"] = "0"
      let contents = Data("one paste".utf8)
      for name in ["Paste.bin", "PastePeer.bin"] {
        let create = try await client.call("PUT", name, mac, data: Data())
        try #require(create.status == 201)
        for _ in 0..<2 {
          let opened = try await client.call("LOCK", name, mac)
          let token = try #require(opened["Lock-Token"])
          let closed = try await client.call("UNLOCK", name, ["Lock-Token": token])
          try #require(closed.status == 204)
          let probe = try await client.call("PROPFIND", name, mac)
          try #require(probe.status == 207)
        }
        let url = try profile.url(name)
        let stale = name == "PastePeer.bin"
        if stale { try server.call(url, upload: peer) }
        let deleted = try await client.call("DELETE", name, mac)
        try #require(
          deleted.status == (stale ? 412 : 403), "\(profile.kind.rawValue) \(deleted.status)")
        if stale {
          try #require(try server.call(url) == Data("another Mac".utf8))
          continue
        }
        try #require(try server.call(url).isEmpty)
        let opened = try await client.call("LOCK", name, mac)
        let token = try #require(opened["Lock-Token"])
        let read = try await client.call("GET", name, mac)
        try #require(read.status == 200 && read.data.isEmpty)
        var fields = mac
        fields["If"] = "(" + token + ")"
        let sent = try await client.call("PUT", name, fields, data: contents)
        try #require(sent.status == 204)
        let done = try await client.call("UNLOCK", name, ["Lock-Token": token])
        try #require(done.status == 204)
        try #require(try server.call(url) == contents)
      }
    }

    /// An open Finder window may refresh the folder while the Replace
    /// prompt still refers to its first listing. No GET is required.
    private func refreshDuringPrompt(_ p: Profile, peer: URL) async throws {
      let account = Account(p, secret: "test-only")
      let remote = Remote(account)
      let storage = try Storage(account)
      let network = try await NetworkVolume(storage, logs: root.appending(path: "journal"))
      defer { network.stop() }
      let headers = ["User-Agent": "WebDAVFS/3.0.0", "Depth": "0"]
      let name = "Refresh.bin"
      let before = try await network.call("PROPFIND", name, headers)
      try #require(before.status == 207)
      try remote.call(p.url(name), upload: peer)
      storage.refresh()
      let after = try await network.call("PROPFIND", name, headers)
      try #require(after.status == 207 && before.data != after.data)
      let deletion = try await network.call("DELETE", name, headers)
      try #require(
        deletion.status == 412, "Unseen revision replaced after refresh (\(deletion.status))")
      try #require(try remote.call(p.url(name)) == Data(contentsOf: peer))
    }

    /// The peer commits only after the operator sees Finder's Replace
    /// prompt. A fresh listing after that point is not new user consent.
    func retryGestures(_ p: Profile, control: Bool) async throws {
      let files = FileManager.default
      let local = root.appending(path: "Volumes", directoryHint: .isDirectory)
      let remote = Remote(Account(p, secret: "test-only"))
      let peer = root.appending(path: "peer-payload")
      let payload = Data("another Mac".utf8)
      try payload.write(to: peer, options: .withoutOverwriting)
      if control { try await refreshDuringPrompt(p, peer: peer) }
      func updatePeer() throws {
        try remote.call(p.url("Peer.bin"), upload: peer)
        try #require(try remote.call(p.url("Peer.bin")) == payload)
      }
      let events = Mutex<[UploadEvent]>([])
      let observe: @Sendable (UploadEvent) -> Void = { event in
        events.withLock { $0.append(event) }
      }
      try await mounted(p, observe: observe) { point, _ in
        for name in ["Before.bin", "Prefix.bin", "Peer.bin"] {
          let count = name == "Before.bin" ? 0 : 131073
          let src = local.appending(component: name)
          let original = try Data(contentsOf: src)
          try await interrupt(src, target: point.appending(component: name), count: count)
          try #require(try remote.call(p.url(name)) == original.prefix(count))
          let receipts = events.withLock { uploads in
            defer { uploads.removeAll(keepingCapacity: true) }
            return uploads.filter { $0.path == name }.compactMap(Receipt.init)
          }
          try #require(
            receipts == (count == 0 ? [.reserved] : [.reserved, .received(Int64(count))]))
        }
        if control {
          let source = local.appending(path: "Before.bin")
          do {
            try files.copyItem(at: source, to: point.appending(path: "Before.bin"))
            Issue.record("Unexpected overwrite before retry")
          } catch let error as CocoaError where error.code == .fileWriteFileExists {}
          try files.copyItem(at: source, to: point.appending(path: "Before 2.bin"))
          let prefix = point.appending(path: "Prefix.bin")
          try files.removeItem(at: prefix)
          try files.copyItem(at: local.appending(path: "Prefix.bin"), to: prefix)
          let raced = point.appending(path: "Peer.bin")
          try #require(try Data(contentsOf: raced).count == 131073)
          try updatePeer()
          #expect(throws: Error.self) { try files.removeItem(at: raced) }
        } else {
          try await waitForGestures([point], peer: updatePeer)
        }
        let receipts = events.withLock { uploads in
          Dictionary(grouping: uploads, by: \.path).mapValues { $0.compactMap(Receipt.init) }
        }
        #expect(receipts["Before.bin", default: []].isEmpty)
        #expect(
          receipts["Prefix.bin"] == [.retained("Prefix.bin"), .reserved, .received(3_145_733)])
        #expect(receipts["Peer.bin"] == [.changed])
        try #require(try remote.call(p.url("Peer.bin")) == payload)
      }
      #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
    }

    enum Receipt: Sendable, Equatable {
      case reserved
      case received(Int64)
      case retained(String)
      case blocked, changed, refused, unexpected
      case unconfirmed(String)

      init?(_ event: UploadEvent) {
        switch event.stage {
        case .confirmed where event.provisional && event.confirmedBytes == nil: self = .reserved
        case .confirmed:
          guard let count = event.confirmedBytes, !event.provisional else {
            self = .unexpected
            return
          }
          self = .received(count)
        case .retained(let name): self = .retained(S3Trash.original(name) ?? "")
        case .refused: self = .refused
        case .deletionBlocked: self = .blocked
        case .retentionReview: self = .changed
        case .retentionFailed(let reason): self = .unconfirmed(reason)
        case .receiving, .progress, .retaining: return nil
        default: self = .unexpected
        }
      }
    }
  }
#endif
