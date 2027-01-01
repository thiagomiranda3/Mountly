#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  private let peerEnv = ProcessInfo.processInfo.environment
  private struct Pair: Sendable {
    let role: String, kind: Provider, root: URL
    var other: String { role == "A" ? "B" : "A" }
    var base: URL { root.appendingPathComponent(role) }
    func signal(_ name: String) -> URL { root.appendingPathComponent(kind.rawValue + "-" + name) }
    func wait(_ name: String) async throws -> String {
      let deadline = ContinuousClock.now + .seconds(45)
      while ContinuousClock.now < deadline {
        if FileManager.default.fileExists(atPath: signal(other + "-failed").path) {
          throw Failure("Peer failed in " + kind.rawValue)
        }
        if let result = try? String(contentsOf: signal(name), encoding: .utf8) { return result }
        try await Task.sleep(for: .milliseconds(30))
      }
      throw Failure("Timeout " + name)
    }
    func watchdog(_ markers: [String]) throws -> () throws -> Void {
      let child = Process()
      child.executableURL = URL(fileURLWithPath: try #require(peerEnv["MOUNTLY_PYTHON"]))
      child.arguments =
        [
          try #require(peerEnv["MOUNTLY_PAUSE"]), String(getpid()),
        ] + markers.map { signal($0).path }
      // A Swift task can resume on a different thread. Avoid waiting for
      // a Foundation run loop associated with the thread that started us.
      let done = DispatchSemaphore(value: 0)
      child.terminationHandler = { _ in done.signal() }
      try child.run()
      return {
        guard done.wait(timeout: .now() + 25) == .success, child.terminationStatus == 0 else {
          throw Failure("Pause failed")
        }
      }
    }
    func sleep(_ name: String) throws {
      let finish = try watchdog([name + "-paused", name + "-B"])
      try finish()
    }

    var races: [String] { ["new.txt", "edit.txt", "late.txt"] }
    var faults: [String] {
      guard role == "A" else { return [] }
      var result = ["reset.txt", "cut.txt"]
      if kind == .s3 { result.append("multipart.txt") }
      if kind == .sftp { result += ["backup-drop.txt", "lost-reply.txt"] }
      return result
    }
    func version(_ name: String, _ peer: String) -> String {
      switch name {
      case "new.txt": "create-" + peer
      case "edit.txt": "edited-" + peer
      case "late.txt": "latest-" + peer
      default: "writer-" + peer
      }
    }
    func input(_ name: String) -> Data {
      if name == "multipart.txt" { return Data(repeating: 99, count: 16 << 20) }
      if name == "cut.txt" {
        return Data("fixture-interrupt-upload".utf8) + Data(repeating: 42, count: 1 << 20)
      }
      return Data(version(name, role).utf8)
    }

    func reopen(_ client: Storage) async throws {
      let journals = base.appendingPathComponent("pending")
      let bridge = try await Bridge.editing(
        client, base: base.appendingPathComponent("disks"), journals: journals)
      let edits = try #require(bridge.edits)
      let point = try await Mount.attach(bridge, base: base.appendingPathComponent("mnt"))
      do {
        let logs = journals.appendingPathComponent(client.profile.id.uuidString)
        let records = try FileManager.default.contentsOfDirectory(
          at: logs, includingPropertiesForKeys: nil
        ).map { try PendingUpload(folder: $0) }
        var pending = Set(faults)
        for path in races {
          if try await wait(path + "-" + role) == "pending" { pending.insert(path) }
        }
        #expect(Set(records.map(\.path)) == pending && records.count == pending.count)
        for path in races + faults {
          let intact = try Data(contentsOf: point.appendingPathComponent(path)) == input(path)
          #expect(intact, "Reopen \(path)")
        }
        for record in records {
          let intact = try Data(contentsOf: record.file) == input(record.path)
          #expect(intact && record.canRecover)
        }
        #expect(await client.statistics().requests == 0)
        // A session reset after moving the original must leave its claim
        // for the originating Mac. Simulate the user reviewing it on reopen.
        if kind.usesRename {
          if role == "A" {
            let record = try #require(records.first { $0.path == "reset.txt" })
            let review = try await client.reviewClaim(record)
            #expect(review.original == nil && review.backup != nil && review.temporary != nil)
            try await client.releaseClaim(review)
            try "ok".write(to: signal("reviewed"), atomically: true, encoding: .utf8)
          } else {
            _ = try await wait("reviewed")
          }
        }
        let items = try await client.list("")
        #expect(!items.contains { $0.name.hasPrefix("Mountly-lock-") })
        let plan = try await edits.compareServer()
        let conflicts = races.filter { pending.contains($0) }
        for name in conflicts {
          let conflict = try #require(plan.first { $0.path == name })
          #expect(conflict.difference == .conflict)
          try await edits.resolve(conflict, as: .both)
          let remote = try Data(contentsOf: point.appendingPathComponent(name))
          #expect(remote == Data(version(name, other).utf8))
        }
        let saved = try FileManager.default.contentsOfDirectory(
          at: point, includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("Local-") }
        #expect(saved.count == conflicts.count)
        for name in conflicts {
          let file = try #require(saved.first { $0.lastPathComponent.hasSuffix("-" + name) })
          #expect(try Data(contentsOf: file) == input(name))
        }
        if kind == .sftp && role == "A" {
          let ack = try #require(plan.first { $0.path == "lost-reply.txt" })
          #expect(ack.difference == .identical)
          try await edits.resolve(ack, as: .acknowledge)
        }
        print("PASS reopened", kind, role, records.count, "journals")
        try "ok".write(to: signal(role + "-reopened"), atomically: true, encoding: .utf8)
      } catch { Issue.record(error, "Reopen \(kind) \(role)") }
      try await Mount.ejectImage(point, owner: bridge)
      bridge.stop()
      rmdir(point.path)
    }

    func run(_ client: Storage) async throws {
      let journals = base.appendingPathComponent("pending")
      let disks = base.appendingPathComponent("disks")
      let bridge = try await Bridge.editing(client, base: disks, journals: journals)
      let edits = try #require(bridge.edits)
      let point = try await Mount.attach(bridge, base: base.appendingPathComponent("mnt"))
      do {
        try await edits.prepareOffline(control: DownloadControl()) { _, _ in }
        if role == "A" {
          try await client.interceptPublication { [weak client] path in
            if ["new.txt", "edit.txt"].contains(path) { try sleep(path) }
            if ["reset.txt", "multipart.txt"].contains(path) {
              try "reset".write(to: signal(path + "-reset"), atomically: true, encoding: .utf8)
              client?.resetSession()
            }
          }
        }
        let logs = journals.appendingPathComponent(client.profile.id.uuidString)
        func publish(_ path: String, _ payload: Data) async throws -> Bool {
          let file = point.appendingPathComponent(path)
          try payload.write(to: file, options: .atomic)
          let change = try #require(try await edits.review(only: path).first)
          if role == "A" && path == "late.txt" {
            try sleep(path)
            client.resetSession()
          }
          var success = false
          do {
            try await edits.publish(change)
            success = true
          } catch let error as Failure {
            print("Retained", kind, role, path, error.status, error.message)
            let records = try FileManager.default.contentsOfDirectory(
              at: logs, includingPropertiesForKeys: nil
            ).map { try PendingUpload(folder: $0) }
            let record = try #require(records.first { $0.path == path })
            #expect(record.canRecover)
            if faults.contains(path) { #expect(record.state == "unconfirmed") }
            let exact = try Data(contentsOf: record.file) == payload
            #expect(exact)
          }
          let intact = try Data(contentsOf: file) == payload
          #expect(intact)
          return success
        }
        func verify(_ path: String, _ expected: String) async throws {
          client.resetSession()
          let e = try await client.stat(path)
          #expect(e.size == Int64(expected.utf8.count), "\(kind) \(path)")
          guard e.size == Int64(expected.utf8.count) else { return }
          let read = try await client.read(path, entry: e, at: 0, count: expected.utf8.count)
          #expect(String(decoding: read, as: UTF8.self) == expected, "\(kind) \(path)")
        }
        try "ready".write(to: signal(role), atomically: true, encoding: .utf8)
        _ = try await wait(other)
        for name in races {
          if role == "B" { _ = try await wait(name + "-paused") }
          let ok = try await publish(name, input(name))
          if name == "late.txt" { #expect(ok == (role == "B")) }
          try (ok ? "ok" : "pending").write(
            to: signal(name + "-" + role), atomically: true, encoding: .utf8)
          let won = try await wait(name + "-" + other) == "ok"
          #expect(ok != won, "\(kind) \(name) requires one winner")
          try await verify(name, version(name, ok ? role : other))
          // Both readers must see the winner before the next independent
          // race starts renaming entries in the directory being verified.
          try "verified".write(
            to: signal(name + "-verified-" + role), atomically: true, encoding: .utf8)
          _ = try await wait(name + "-verified-" + other)
          print("Peer", kind, role, name, ok)
        }
        if role == "A" {
          for name in faults {
            // Stop the actual client while its upload is inside the transport.
            let monitor =
              try name == "cut.txt" ? watchdog(["stopped", "disconnected", "inflight"]) : nil
            let ok = try await publish(name, input(name))
            try monitor?()
            #expect(!ok, "\(kind) \(name) should remain pending")
            if name == "reset.txt" || name == "multipart.txt" {
              #expect(FileManager.default.fileExists(atPath: signal(name + "-reset").path))
            }
            if (name == "reset.txt" && kind != .s3) || name == "backup-drop.txt" {
              let records = try FileManager.default.contentsOfDirectory(
                at: logs, includingPropertiesForKeys: nil
              ).map { try PendingUpload(folder: $0) }
              let names = try #require(records.first { $0.path == name }?.locations)
              let backup = try #require(names.backup)
              try await verify(backup, "baseline")
              try await verify(names.temporary, "writer-A")
              let items = try await client.list("")
              #expect(!items.contains { $0.name == name })
              if name == "reset.txt", let claim = names.reservation {
                #expect(items.contains { $0.name == claim && $0.directory })
              }
            } else {
              try await verify(name, name == "lost-reply.txt" ? "writer-A" : "baseline")
            }
          }
          try "done".write(to: signal("done"), atomically: true, encoding: .utf8)
        } else {
          _ = try await wait("done")
        }
      } catch {
        try? "failed".write(to: signal(role + "-failed"), atomically: true, encoding: .utf8)
        Issue.record(error, "\(role) \(kind)")
      }
      try await Mount.ejectImage(point, owner: bridge)
      bridge.stop()
      rmdir(point.path)
    }
  }

  @Test(.enabled(if: peerEnv["MOUNTLY_PEER"] != nil))
  func twoMacs() async throws {
    let ports = try #require(peerEnv["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap {
      Int($0)
    }
    let role = try #require(peerEnv["MOUNTLY_PEER"])
    let root = URL(fileURLWithPath: try #require(peerEnv["MOUNTLY_PEERS"]))
    for (kind, port) in zip(fixtureProviders, ports) {
      var p = Profile()
      p.name = "Peers-" + role + "-" + String(p.id.uuidString.prefix(8))
      p.kind = kind
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.localEdits = true
      p.known = try #require(peerEnv["MOUNTLY_TEST_HOSTS"])
      p.root = "Peers-" + kind.rawValue
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      }
      let pair = Pair(role: role, kind: kind, root: root)
      let identity = pair.signal(role + "-id")
      if peerEnv["MOUNTLY_REOPEN"] == "1" {
        p.id = try #require(UUID(uuidString: try String(contentsOf: identity, encoding: .utf8)))
        p.name = "Peers-" + role + "-" + String(p.id.uuidString.prefix(8))
        if p.kind.usesFTP { p.exclusiveFTPWriter = true }
        try await pair.reopen(Storage(Account(p, secret: "test-only")))
      } else {
        try p.id.uuidString.write(to: identity, atomically: true, encoding: .utf8)
        if p.kind.usesFTP { p.exclusiveFTPWriter = true }
        try await pair.run(Storage(Account(p, secret: "test-only")))
      }
    }
  }
#endif
