#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  /// An actual rclone child reads a test-only WebDAV endpoint through a
  /// crypt remote. The server holds just one request, before any response.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CLOUD_INTERRUPTS"] != nil))
  func cloudInterruptionFixture() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(
      fileURLWithPath: try #require(env["MOUNTLY_CLOUD_INTERRUPTS"]), isDirectory: true)
    let tool = URL(fileURLWithPath: try #require(env["MOUNTLY_RCLONE"]))
    let config = root.appendingPathComponent("reader.conf")
    let original = try Data(contentsOf: root.appendingPathComponent("original"))
    for mode in [
      "reset-list", "cancel-list", "cancel-browse", "cancel-finder", "reset-read", "cancel-read",
      "pause-copy", "cancel-copy",
    ] {
      let payload = mode.hasSuffix("-read")
      let reset = mode.hasPrefix("reset-")
      var p = Profile()
      p.kind = .crypt
      p.host = "reader"
      p.name = "Cloud interrupts"
      var account = Account(p)
      account.fixtureRemote = try Rclone(profile: p, binary: tool, config: config)
      let storage = try Storage(account)
      let item = Entry(name: "file", size: Int64(original.count))
      let signal = root.appendingPathComponent(mode + ".ready")
      let permit = root.appendingPathComponent(mode + ".go")
      try Data(mode.utf8).write(
        to: root.appendingPathComponent("arm"), options: .withoutOverwriting)
      defer { try? Data().write(to: permit, options: .withoutOverwriting) }
      let generation = storage.sessionGeneration
      let control = DownloadControl()
      let job = Task {
        switch mode {
        case "pause-copy", "cancel-copy":
          _ = try await storage.resolveForCopy(
            "file", fresh: true, session: generation, control: control, during: 0)
        case "cancel-browse":
          _ = try await storage.browse("", session: generation)
        case "cancel-finder":
          _ = try await storage.finderList("")
        case _ where payload:
          _ = try await storage.read("file", entry: item, at: 13, count: 4096, session: generation)
        default:
          _ = try await storage.list("", session: generation)
        }
      }
      let end = ContinuousClock.now + .seconds(15)
      while !FileManager.default.fileExists(atPath: signal.path) {
        guard ContinuousClock.now < end else {
          job.cancel()
          throw Failure("No blocked \(mode) request reached the server")
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      let start = ContinuousClock.now
      switch mode {
      case "pause-copy": control.pause()
      case "cancel-copy": control.cancel()
      case _ where reset: storage.resetSession()
      default: job.cancel()
      }
      let follow = Task {
        try await storage.read("file", entry: item, at: 17, count: 8193)
      }
      do {
        try await job.value
        Issue.record("Delivered cancelled \(mode) response")
      } catch let failure as Failure where reset {
        #expect(failure.status == Storage.readSessionChanged.status)
      } catch is DownloadPaused where mode == "pause-copy" {
        control.resume()
      } catch is CancellationError where !reset && mode != "pause-copy" {}
      let stop = ContinuousClock.now
      let result = try await follow.value
      let now = ContinuousClock.now
      print("CLOUD_STOP", mode, "cancel", stop - start, "next", now - start)
      try #require(result == original[17..<(17 + 8193)])
      if mode == "pause-copy" {
        let retried = try await storage.resolveForCopy(
          "file", fresh: true, session: generation, control: control)
        #expect(retried.sequence == 1 && retried.entry?.size == Int64(original.count))
      }
      #expect(stop - start < .seconds(2), "Stalled \(mode) did not retire")
      #expect(now - start < .seconds(3), "Stalled \(mode) held the file queue")
    }
  }
#endif
