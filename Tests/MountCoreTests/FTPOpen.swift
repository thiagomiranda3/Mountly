import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private func interruptBeforeRetry(_ client: Storage, job: Journal, digest: Data, cancel: Bool)
    async throws
  {
    let resume = DispatchSemaphore(value: 0)
    let (observed, signal) = AsyncStream<Void>.makeStream()
    try await client.observeWriteStages { stage in
      guard stage == "initialListInterrupted" else { return }
      signal.yield()
      if resume.wait(timeout: .now() + 10) == .timedOut { Issue.record("Gate timed out") }
    }
    let request = Task {
      defer { signal.finish() }
      try await client.apply(.put(job.file, nil), to: "sample.bin", expected: digest, journal: job)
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
        "during", "later", "competing",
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
              client, job: job, digest: digest, cancel: mode == "cancel")
          } else {
            try await client.apply(.put(job.file, nil), to: path, expected: digest, journal: job)
          }
          #expect(mode == "first", "Unexpected confirmation on \(kind) \(mode)")
          try job.confirmed()
        } catch {
          let failure = error as? Failure
          print("FTP result", kind, mode, error.localizedDescription)
          #expect(mode != "first", "Lost safe initial listing on \(kind)")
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
