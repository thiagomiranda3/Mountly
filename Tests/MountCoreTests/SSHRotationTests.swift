#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  private let rotation = ProcessInfo.processInfo.environment

  /// Keep a real edit image open while another host takes the exact port.
  /// The only data fixture on the disk is deliberately tiny.
  @Test(.enabled(if: rotation["MOUNTLY_SSH_ROTATION"] != nil))
  func sshRotationDuringEdit() async throws {
    let root = URL(
      filePath: try #require(rotation["MOUNTLY_SSH_ROTATION"]), directoryHint: .isDirectory)
    let fm = FileManager.default
    func changeHost(_ state: String) async throws {
      try Data().write(to: root.appendingPathComponent(state + ".requested"))
      let ready = root.appendingPathComponent(state + ".ready")
      let deadline = ContinuousClock.now + .seconds(15)
      while !fm.fileExists(atPath: ready.path) {
        guard ContinuousClock.now < deadline else { throw Failure("Host switch timed out") }
        try await Task.sleep(for: .milliseconds(10))
      }
    }
    var p = Profile()
    p.kind = .sftp
    p.host = "127.0.0.1"
    p.name = "SSH-" + String(p.id.uuidString.prefix(8))
    p.port = try #require(rotation["MOUNTLY_SSH_PORT"].flatMap(Int.init))
    p.user = "fixture"
    p.known = root.appendingPathComponent("known").path
    p.localEdits = true
    p.readOnly = false
    let draft = Account(p, secret: "test-only")
    let original = try #require(rotation["MOUNTLY_SSH_ORIGINAL"])
    let replacement = try #require(rotation["MOUNTLY_SSH_REPLACEMENT"])
    try #require(original != replacement)
    let body = Data("Local edit which must survive a change of server".utf8)
    let name = "note.txt"
    let logs = root.appendingPathComponent("pending")
    let disks = root.appendingPathComponent("disks")
    func confirmLocal(_ file: URL) throws {
      let items = try fm.contentsOfDirectory(
        at: logs.appendingPathComponent(p.id.uuidString), includingPropertiesForKeys: nil
      )
      .map { try PendingUpload(folder: $0) }
      try #require(items.count == 1)
      let record = try #require(items.first)
      #expect(record.path == name)
      #expect(record.canRecover)
      #expect(try Data(contentsOf: record.file) == body)
      #expect(try Data(contentsOf: file) == body)
    }
    for restarted in [false, true] {
      let storage = try Storage(draft)
      let bridge = try await Bridge.editing(storage, base: disks, journals: logs)
      let edits = try #require(bridge.edits)
      let point = try await Mount.attach(bridge, base: root.appendingPathComponent("mnt"))
      let local = point.appendingPathComponent(name)
      do {
        if !restarted {
          try await edits.prepareOffline(control: DownloadControl()) { _, _ in }
          #expect(try Data(contentsOf: local) == Data("First server".utf8))
          try body.write(to: local, options: .atomic)
          let change = try #require(try await edits.review(only: name).first)
          try await changeHost("replacement")
          storage.resetSession()
          do {
            try await edits.publish(change)
            Issue.record("Published to an unrecognized SSH server")
          } catch let failure as Failure {
            #expect(failure.status == 403 && !failure.interrupted)
          }
          try confirmLocal(local)
          do {
            _ = try await draft.testConnection()
            Issue.record("Connection test accepted a changed SSH host")
          } catch let issue as SSHHostIssue {
            #expect(issue.reason == .changed)
            #expect(issue.fingerprint == replacement)
          }
          print("PASS SSH changed server refused, local edit and recovery file preserved")
        } else {
          try confirmLocal(local)
          #expect(await storage.statistics().requests == 0)
          try await changeHost("original")
          storage.resetSession()
          #expect(try await draft.testConnection() == .verifiedSSH(original))
          let entry = try await storage.stat(name)
          let bytes = try await storage.read(name, entry: entry, at: 0, count: 12)
          #expect(bytes == Data("First server".utf8))
          try confirmLocal(local)
          print("PASS SSH edit and journal reopen offline, original readable without replay")
        }
      } catch {
        Issue.record(error)
      }
      try await Mount.ejectImage(point, owner: bridge)
      bridge.stop()
      rmdir(point.path)
    }
  }
#endif
