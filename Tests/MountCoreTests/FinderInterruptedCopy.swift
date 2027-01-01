#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    // A disposable process exits with an open descriptor on our own
    // hidden mount. Never signal Finder, a system helper or an editor.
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
        try await mounted(p, observe: observe) { point, _ in
          let empty = point.appending(path: "Empty.bin")
          try Data().write(to: empty, options: .withoutOverwriting)
          #expect(take("Empty.bin") == [.reserved])
          for name in names {
            let path = point.appending(path: name)
            let original = root.appending(path: name)
            let count = name == "Prefix.bin" ? 131073 : 0
            try await interrupt(original, target: path, count: count)
            let receipt = try remote.call(p.url(name))
            try #require(receipt == all.prefix(count))
            #expect(
              take(name) == (count == 0 ? [.reserved] : [.reserved, .received(Int64(count))]))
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
        #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
        print("PASS exit before content, after prefix, peer change and retry", kind.rawValue)
      }
    }

    private enum Receipt: Equatable {
      case reserved
      case received(Int64)
      case retained(String)
      case blocked, changed, unexpected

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
        case .deletionBlocked: self = .blocked
        case .retentionFailed: self = .changed
        case .receiving, .progress, .retaining: return nil
        default: self = .unexpected
        }
      }
    }
  }
#endif
