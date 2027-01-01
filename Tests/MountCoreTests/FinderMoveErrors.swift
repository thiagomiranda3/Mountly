#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// Move across real volumes. The source cannot rely on WebDAVFS reporting
    /// a close error from the destination before the copy engine calls unlink.
    func moveErrorGestures(_ bucket: Profile, _ ssh: Profile, control: Bool) async throws {
      let names: Set<String> = ["Late.bin", "Cross.bin"]
      let local = root.appending(path: "Volumes")
      let account = Account(bucket, secret: "test-only")
      let peers = root.appending(path: "Peers")
      let state = Mutex(
        (started: Set<String>(), failed: [String: FinderRecovery](), blocked: Set<String>()))
      try await mounted(
        bucket,
        observe: { event in
          let name = event.path
          guard names.contains(name) else { return }
          switch event.stage {
          case .receiving where !event.provisional:
            guard state.withLock({ $0.started.insert(name).inserted }) else { return }
            do {
              try Remote(account).call(bucket.url(name), upload: peers.appending(component: name))
            } catch { Issue.record(error, "Independent write failed for \(name)") }
          case .failed:
            #expect(event.localCopyVerified)
            #expect(event.recovery?.matches(bucket.id, path: name) == true)
            state.withLock { $0.failed[name] = event.recovery }
          case .confirmed where !event.provisional:
            Issue.record("Confirmed a failed move of \(name)")
          default: break
          }
        }
      ) { first, _ in
        try await mounted(
          ssh,
          observe: { event in
            guard case .deletionBlocked = event.stage else { return }
            state.withLock { _ = $0.blocked.insert(event.path) }
          }
        ) { second, _ in
          if control {
            for (from, to, name) in [
              (second, local, "Guard.bin"), (local, first, "Late.bin"),
              (second, first, "Cross.bin"),
            ] {
              let input = from.appending(component: name)
              do {
                try FileManager.default.moveItem(at: input, to: to.appending(component: name))
                print("MOVE", name, "returned success")
              } catch {
                print("MOVE", name, "returned", (error as NSError).code)
              }
            }
          } else {
            try await waitForGestures([first, second])
          }
        }
      }
      let result = state.withLock { $0 }
      print("MOVE blocked", result.blocked.sorted(), "warned", result.failed.keys.sorted())
      #expect(result.started == names)
      #expect(Set(result.failed.keys) == names)
      #expect(result.blocked.contains("Guard.bin"))
      // The second client and the source may no longer be available.
      // Export without fetching from either mounted volume.
      let folder = root.appending(path: "journal/" + bucket.id.uuidString)
      let jobs = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil)
      try #require(jobs.count == names.count)
      let output = try await LocalCopyFolder.inspect(root)
      for url in jobs {
        let job = try PendingUpload(folder: url)
        try #require(names.contains(job.path))
        try #require(try job.hasVerifiedPayload())
        let copy = try #require(result.failed[job.path])
        try copy.export(to: root.appending(component: "Recovered-" + job.path), in: output)
        try #require(try PendingUpload(folder: job.id) == job)
      }
    }
  }
#endif
