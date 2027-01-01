#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// Observe the transport from the lab. The app needs no timer, trace
    /// or path history for this experiment. Do not open the files to sample.
    func browseGestures(_ bucket: Profile, _ ssh: Profile, control: Bool) async throws {
      try await mounted(bucket) { first, a in
        try await mounted(ssh) { second, b in
          // The system can request one or more aligned ranges alongside
          // the same full GET. Count whole-file reads separately.
          let fullReads = Mutex<[String: [Int64]]>([:])
          for (bridge, label) in [(a, "S3"), (b, "SFTP")] {
            bridge.testObserver.withLock { observer in
              observer = Bridge.TestObserver(read: { size, range, partial in
                if control && !partial {
                  fullReads.withLock { $0[label, default: []].append(size) }
                }
                let clock = Int64(Date().timeIntervalSince1970 * 1000)
                let mode = partial ? "range" : "full"
                let line = "FINDER_READ \(clock) \(label) \(mode) \(size) \(range)\n"
                try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
              })
            }
          }
          defer {
            a.testObserver.withLock { $0 = nil }
            b.testObserver.withLock { $0 = nil }
          }
          var previous: [String: [Int64]] = [:]
          func snapshot(_ phase: String) throws {
            for (bridge, label) in [(a, "S3"), (b, "SFTP")] {
              let health = bridge.storage.transportHealth
              let counts =
                ["LIST", "HEAD", "GET"].map { Int64(health.operations[$0, default: 0]) }
                + [
                  health.downloaded, Int64(health.failures),
                  Int64(bridge.connections.statistics.requests),
                ]
              if phase == "sample", previous[label] == counts { continue }
              previous[label] = counts
              let clock = Int64(Date().timeIntervalSince1970 * 1000)
              let example = counts.map { String($0) }.joined(separator: " ")
              let line = "BROWSE \(clock) \(label) \(phase) \(example)\n"
              try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
            }
          }
          try snapshot("ready")
          if control {
            for (point, bridge, label) in [(first, a, "S3"), (second, b, "SFTP")] {
              let names = try FileManager.default.contentsOfDirectory(atPath: point.path)
              let name = "Read-" + label + ".bin"
              try #require(names.contains(name))
              try snapshot("list")
              let before = bridge.storage.transportHealth
              try #require(before.operations["GET", default: 0] == 0)
              try FileManager.default.copyItem(
                at: point.appending(component: name),
                to: root.appending(path: "Volumes").appending(component: name))
              try snapshot("copy")
              let after = bridge.storage.transportHealth
              let size = Int64((8 << 20) + label.utf8.count)
              let reads = fullReads.withLock { $0[label, default: []] }
              try #require(reads == [size])
              try #require(after.operations["GET", default: 0] >= 1)
              try #require(after.failures == 0)
              try #require(after.downloaded >= before.downloaded + size)
            }
          } else {
            try await waitForGestures([first, second], observe: { try snapshot("sample") })
          }
          try snapshot("end")
        }
      }
    }
  }
#endif
