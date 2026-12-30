import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private func interruptBeforeRetry(
    _ client: Storage, cancel: Bool, marker: String = "initialListInterrupted",
    _ operation: @escaping @Sendable () async throws -> Void
  )
    async throws
  {
    let resume = DispatchSemaphore(value: 0)
    let (observed, signal) = AsyncStream<Void>.makeStream()
    try await client.observeWriteStages { stage in
      guard stage == marker else { return }
      signal.yield()
      if resume.wait(timeout: .now() + 10) == .timedOut { Issue.record("Gate timed out") }
    }
    let request = Task {
      defer { signal.finish() }
      try await operation()
    }
    var paused = false
    for await _ in observed {
      paused = true
      if cancel { request.cancel() } else { client.resetSession() }
      resume.signal()
      break
    }
    #expect(paused)
    try await request.value
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CONTROL_TRIAL"] != nil))
  func ftpControlBeforeLogin() async throws {
    let serverList = try #require(ProcessInfo.processInfo.environment["MOUNTLY_CONTROL_TRIAL"])
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let payload = Data("fixture upload".utf8)
    try payload.write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    for row in serverList.split(separator: ",") {
      let parts = row.split(separator: "=")
      try #require(parts.count == 2)
      let mode = String(parts[0])
      var p = Profile()
      p.kind = .implicitFTPS
      p.host = "127.0.0.1"
      p.port = try #require(Int(parts[1]))
      p.user = "fixture"
      p.root = mode
      p.name = "Control " + mode
      p.readOnly = false
      let storage = try Storage(Account(p, secret: "test-only"))
      let request: @Sendable () async throws -> Void = {
        try await storage.apply(.put(file, nil), to: "new.txt")
      }
      if mode == "reset" {
        do { try await request() } catch {
          Issue.record(error, "initial reset must be retried before any login or transfer")
        }
      } else if mode == "cancel" || mode == "session" {
        do {
          try await interruptBeforeRetry(storage, cancel: mode == "cancel", request)
          Issue.record("Interrupted upload succeeded")
        } catch {
          #expect((mode == "cancel") == (error is CancellationError))
          if mode == "session" {
            let failure = error as? Failure
            #expect(failure?.status == 502 && failure?.interrupted == false)
          }
        }
      } else {
        await #expect(throws: Failure.self) { try await request() }
      }
      #expect(storage.activeReservations == 0)
      #expect(try Data(contentsOf: file) == payload)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_FTP_OPEN_TEST"] == "1"))
  func ftpInitialListing() async throws {
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data(repeating: 77, count: 65536)
    for (kind, port) in zip(fixtureProviders, ports) where kind.usesFTP {
      for mode in [
        "first", "repeat", "changed", "claim", "reserved", "published", "cancel", "session",
        "during", "later", "competing", "early226", "twice226", "refused", "list226",
        "image226", "snapshot226", "visible226", "finder226", "cancel226", "session226",
        "direct226", "prepare226", "reserved226",
        "staged226",
      ] {
        var p = Profile()
        p.kind = kind
        p.name = "Initial list"
        p.host = "127.0.0.1"
        p.port = port
        p.user = "fixture"
        p.allowPlain = true
        p.readOnly = false
        p.root = "Opening-" + kind.rawValue + "-" + mode
        let client = try Storage(Account(p, secret: "test-only"))
        let path = "sample.bin"
        if mode == "direct226" {
          let remote = Remote(Account(p, secret: "test-only"))
          #expect(throws: Failure.self) { try remote.list("") }
          #expect(remote.requests == 1 && remote.handle == nil)
          continue
        }
        let recovered = [
          "early226", "list226", "finder226", "image226", "snapshot226", "visible226",
        ].contains(mode)
        if recovered || ["twice226", "refused", "cancel226", "session226"].contains(mode) {
          do {
            let existing: Entry
            switch mode {
            case "list226":
              let values = try await client.list("")
              existing = try #require(values.first)
            case "finder226":
              let values = try await client.finderList("")
              existing = try #require(values.first)
            case "image226":
              let values = try await client.imageEntries("", remaining: 1)
              existing = try #require(values.first)
            case "snapshot226":
              let (values, _) = try await client.snapshot("")
              existing = try #require(values.first)
            case "visible226":
              let shown = try await client.visiblePath(path, pages: FolderPages())
              #expect(shown == path)
              existing = try await client.stat(path)
            case "cancel226", "session226":
              try await interruptBeforeRetry(
                client, cancel: mode == "cancel226", marker: "directoryListInterrupted"
              ) {
                _ = try await client.stat(path)
              }
              Issue.record("Retried despite cancellation or a new session")
              continue
            default:
              existing = try await client.stat(path)
            }
            #expect(recovered && existing.size == 13 && existing.name == path)
            #expect(try await client.stat(path).size == 13)
          } catch is CancellationError {
            #expect(mode == "cancel226")
          } catch let failure as Failure {
            #expect(!recovered && mode != "cancel226")
            #expect(failure.status == 502)
            #expect(failure.interrupted == (mode == "twice226"))
            if mode == "twice226" {
              #expect(failure.message == L("Listagem incompleta."))
            }
            if mode == "session226" {
              #expect(failure.message == Storage.readSessionChanged.message)
            }
          }
          let sample = await client.statistics()
          #expect(sample.requests == (recovered || mode == "twice226" ? 2 : 1))
          #expect(sample.entries == (recovered ? 1 : 0))
          if !recovered { #expect(!sample.connected) }
          #expect(client.activeReservations == 0)
          continue
        }
        let job = try Journal(
          profile: p, path: path, size: Int64(data.count), version: "", base: root)
        let writer = try JournalWriter(job)
        try writer.write(contentsOf: data)
        try writer.finish()
        let digest = try fileDigest(job.file)
        try job.beginUpload(digest)
        do {
          if mode == "cancel" || mode == "session" {
            try await interruptBeforeRetry(
              client, cancel: mode == "cancel"
            ) {
              try await client.apply(.put(job.file, nil), to: path, expected: digest, journal: job)
            }
          } else {
            try await client.apply(.put(job.file, nil), to: path, expected: digest, journal: job)
          }
          #expect(
            mode == "first" || mode == "prepare226", "Unexpected confirmation on \(kind) \(mode)")
          try job.confirmed()
        } catch {
          let failure = error as? Failure
          print("FTP result", kind, mode, error.localizedDescription)
          #expect(mode != "first" && mode != "prepare226", "Lost safe initial listing on \(kind)")
          #expect((mode == "cancel") == (error is CancellationError))
          if mode == "session" {
            #expect(failure?.status == 502 && failure?.interrupted == false)
          } else if mode != "cancel" {
            let conflict = ["changed", "during", "later", "competing"].contains(mode)
            #expect(failure?.status == (conflict ? 412 : 502))
          }
          try job.record(failure?.status == 412 ? "conflict" : "unconfirmed")
          let retained = try PendingUpload(folder: job.folder)
          let export = root.appendingPathComponent(UUID().uuidString)
          #expect(try retained.export(to: export))
          #expect(try Data(contentsOf: export) == data)
        }
        #expect(client.activeReservations == 0)
      }
    }
  }
#endif
