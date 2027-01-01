#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    @MainActor static func inspectVolume(_ point: URL, bridge: Bridge) async throws {
      let systemPath = MountTable.comparable(point.path)
      let privatePoint =
        systemPath.hasPrefix("/var/") || systemPath.hasPrefix("/tmp/")
        ? URL(filePath: "/private" + systemPath, directoryHint: .isDirectory) : point
      let child = privatePoint.appending(
        path: "Unrelated-" + UUID().uuidString, directoryHint: .isDirectory)
      let nested = privatePoint.appending(
        path: "Absent-" + UUID().uuidString, directoryHint: .isDirectory)
      let then = ContinuousClock.now
      let before = bridge.connections.statistics.requests
      let same = Mount.samePoint(point, privatePoint)
      let different = Mount.samePoint(point, child)
      let requests = bridge.connections.statistics.requests
      let volume = try MountTable.volume(at: privatePoint)
      let contained = try MountTable.contains(nested)
      try Mount.checkOwner(bridge, at: privatePoint)
      let presence = try await Mount.presence(privatePoint, owner: bridge)
      let checks = bridge.connections.statistics.requests
      let elapsed = then.duration(to: .now)
      print("MOUNT IDENTITY", same, different, requests - before, checks - requests, elapsed)
      #expect(same && !different)
      #expect(volume != nil && !contained)
      #expect(presence == .present)
      #expect(checks == before, "Mount identity unexpectedly reached the file server")
    }

    // Hold a real listing on the S3 connection while the browser waits.
    // The menu must still reject an unrelated path and ask diskutil to
    // detach. Stop the command at launch to keep this fixture available.
    static func blockedLookup(_ point: URL, bridge: Bridge) async throws {
      let latch = DispatchSemaphore(value: 0)
      let gate = AsyncStream<Void>.makeStream()
      let firstPage = Mutex(true)
      try await bridge.storage.observeDirectoryPages { _, _, _ in
        guard
          firstPage.withLock({ flag in
            defer { flag = false }
            return flag
          })
        else { return }
        gate.continuation.yield()
        gate.continuation.finish()
        #expect(latch.wait(timeout: .now() + 6) == .success, "Menu waited on the listing")
      }
      let timeout = Task {
        try await Task.sleep(for: .seconds(8))
        gate.continuation.finish()
      }
      let dir = point.appending(path: "Stalled", directoryHint: .isDirectory)
      let reader = Task.detached {
        defer { gate.continuation.finish() }
        return try FileManager.default.contentsOfDirectory(atPath: dir.path)
      }
      do {
        defer {
          latch.signal()
          timeout.cancel()
        }
        var wait = gate.stream.makeAsyncIterator()
        let ready: Void? = await wait.next()
        try #require(ready != nil, "S3 listing did not stall")
        let start = ContinuousClock.now
        try await inspectVolume(point, bridge: bridge)
        do {
          let busy: @Sendable (String, Bool) -> Int32? = { _, _ in EBUSY }
          try await Mount.$commandFault.withValue(busy) {
            try await Mount.detach(point, owner: bridge)
          }
          Issue.record("Unexpected unmount")
        } catch let failure as Mount.CommandFailure {
          #expect(
            !failure.started && failure.operation == "diskutil unmount" && failure.code == EBUSY)
        }
        let elapsed = start.duration(to: .now)
        #expect(elapsed < .seconds(2))
        print("PASS checked identity during blocked S3 listing", elapsed)
      } catch {
        _ = await reader.result
        throw error
      }
      let contents = try await reader.value
      #expect(contents == ["Check.txt"])
    }
  }
#endif
