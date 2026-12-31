#if DEBUG
  import AppKit
  import Foundation
  import Testing

  @testable import MountCore

  /// Exercise the file URL representation without replacing the user's clipboard.
  @MainActor private func transferURLs(_ files: [URL]) throws -> [URL] {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    try #require(board.writeObjects(files.map { $0 as NSURL }))
    let received = try #require(
      board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        as? [URL])
    try #require(received.count == files.count && received.allSatisfy(\.isFileURL))
    return received
  }

  struct FinderRoundTrip {
    let root: URL
    let ports: [Int]
    let hosts: String

    init(_ env: [String: String]) throws {
      root = URL(filePath: try #require(env["MOUNTLY_ROUNDTRIP_ROOT"]), directoryHint: .isDirectory)
      try #require(root.lastPathComponent.hasPrefix("mountly-finder-"))
      ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) })
      hosts = try #require(env["MOUNTLY_TEST_HOSTS"])
      try #require(ports.count == fixtureProviders.count)
    }

    func profile(_ kind: Provider, hidden: Bool, writable: Bool) throws -> Profile {
      var p = Profile()
      p.kind = kind
      p.name = "Roundtrip-" + String(p.id.uuidString.prefix(8))
      p.host = "127.0.0.1"
      p.port = ports[try #require(fixtureProviders.firstIndex(of: kind))]
      p.allowPlain = true
      p.user = "fixture"
      p.known = hosts
      p.root = "Finder-" + kind.rawValue
      p.readOnly = !writable
      p.localDisk = false
      p.localEdits = false
      if kind == .s3 { p.bucket = "mountly-test" }
      if kind.usesFTP && writable { p.exclusiveFTPWriter = true }
      p.hiddenInFinder = hidden
      return p
    }

    func mounted(
      _ p: Profile, test: (URL, Bridge) async throws -> Void
    ) async throws {
      let storage = try Storage(Account(p, secret: "test-only"))
      let bridge = try Bridge(storage, journalRoot: root.appending(path: "journal")) { event in
        print("ROUNDTRIP event", p.kind.rawValue, event.path, event.stage)
      }
      let point = try await Mount.attach(bridge, base: root.appending(path: "Volumes"))
      do {
        var flags = statfs()
        try #require(statfs(point.path, &flags) == 0)
        try #require((flags.f_flags & UInt32(MNT_DONTBROWSE) != 0) == p.hiddenInFinder)
        try #require((flags.f_flags & UInt32(MNT_RDONLY) != 0) == !p.canWrite)
        try await test(point, bridge)
      } catch {
        Issue.record(error, "\(p.kind.rawValue) hidden=\(p.hiddenInFinder)")
      }
      try await Mount.detach(point, owner: bridge)
      bridge.stop()
      rmdir(point.path)
    }

    func exerciseVisibility() async throws {
      for kind in fixtureProviders {
        for hidden in [false, true] {
          let p = try profile(kind, hidden: hidden, writable: false)
          try await mounted(p) { point, bridge in
            let start = await bridge.storage.statistics()
            try await Task.sleep(for: .milliseconds(800))
            let idle = await bridge.storage.statistics()
            let link = point.appending(path: "Studio/Localização + #1.txt")
            let urls = try await transferURLs([link])
            let selected = await bridge.storage.statistics()
            if await FinderCommands.enabled {
              try await FinderCommands.inspect(link, under: root)
              print("PASS Finder inspected", kind.rawValue, hidden ? "hidden" : "visible")
            }
            let data = try Data(contentsOf: try #require(urls.first))
            try #require(data == Data("Finder fixture".utf8))
            print(
              "PASS Finder visibility", kind.rawValue, hidden ? "hidden" : "visible", "initial",
              start.requests, "idle", idle.requests - start.requests, "select",
              selected.requests - idle.requests)
          }
        }
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ROUNDTRIP_ROOT"] != nil))
  func finderRoundTripLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let lab = try FinderRoundTrip(env)
    try await lab.exerciseVisibility()
  }
#endif
