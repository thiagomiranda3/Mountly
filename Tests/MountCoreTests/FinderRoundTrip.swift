#if DEBUG
  import AppKit
  import Foundation
  import Synchronization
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
      if writable && ProcessInfo.processInfo.environment["MOUNTLY_FINDER_GUARD"] == "1" {
        p.protectFinderDeletes = true
      }
      p.localDisk = false
      p.localEdits = false
      if kind == .s3 { p.bucket = "mountly-test" }
      if kind.usesFTP && writable { p.exclusiveFTPWriter = true }
      p.hiddenInFinder = hidden
      return p
    }

    func mounted(
      _ p: Profile, observe: (@Sendable (UploadEvent) -> Void)? = nil,
      test: (URL, Bridge) async throws -> Void
    ) async throws {
      try await Self.mounted(p, root: root, observe: observe, test: test)
    }

    static func mounted(
      _ p: Profile, root: URL, observe: (@Sendable (UploadEvent) -> Void)? = nil,
      audit: FinderCopyAudit? = nil,
      test: (URL, Bridge) async throws -> Void
    ) async throws {
      let storage = try Storage(Account(p, secret: "test-only"))
      let failures = Mutex<[String]>([])
      let bridge = try Bridge(storage, journalRoot: root.appending(path: "journal")) { event in
        audit?.observe(event)
        if event.needsFinderRefresh {
          failures.withLock { $0.append(event.path + " stale size after upload") }
        }
        if let observe {
          observe(event)
          return
        }
        switch event.stage {
        case .openingBlocked: print("PREVIEW incomplete opening refused", p.kind.rawValue)
        case .deletionBlocked: failures.withLock { $0.append(event.path + " blocked") }
        case .refused(let error), .failed(let error), .retentionReview(let error),
          .retentionFailed(let error),
          .saveFolderFailed(let error), .saveAttributesFailed(let error),
          .moveFailed(let error), .s3DeletionFailed(let error):
          failures.withLock { $0.append(event.path + " " + error) }
        default: break
        }
      }
      if let audit {
        bridge.testObserver.withLock {
          $0 = Bridge.TestObserver(
            response: { path, method, status, flags, _ in
              audit.response(path, method, status, flags: flags)
            },
            upload: { path, size in
              audit.upload(path, size: size)
            })
        }
      }
      let options = ProcessInfo.processInfo.environment
      if audit == nil, options["MOUNTLY_FINDER_ROUNDTRIP"] == "gestures",
        options["MOUNTLY_GESTURE_TRACE"] == "1", let trace = options["MOUNTLY_GESTURE_SOURCE"],
        !trace.isEmpty
      {
        bridge.testObserver.withLock {
          $0 = Bridge.TestObserver(
            read: { size, range, _ in print("GESTURE", p.kind.rawValue, "read", size, range) },
            response: { path, method, status, _, _ in
              guard path == trace || path == "._" + trace else { return }
              let resource = path == trace ? "item" : "attributes"
              let form =
                path.utf8.elementsEqual(path.precomposedStringWithCanonicalMapping.utf8)
                ? "NFC" : "other"
              print("GESTURE", p.kind.rawValue, resource, form, method, status)
            },
            upload: { path, size in
              if path == trace { print("GESTURE", p.kind.rawValue, "upload", size ?? -1) }
            })
        }
      }
      let point = try await Mount.attach(bridge, base: root.appending(path: "Volumes"))
      do {
        var flags = statfs()
        try #require(statfs(point.path, &flags) == 0)
        try #require((flags.f_flags & UInt32(MNT_DONTBROWSE) != 0) == p.hiddenInFinder)
        try #require((flags.f_flags & UInt32(MNT_RDONLY) != 0) == !p.canWrite)
        try await test(point, bridge)
      } catch is ExpectationFailedError {
        // #require already recorded the failure. Still eject this volume.
      } catch {
        Issue.record(error, "\(p.kind.rawValue) hidden=\(p.hiddenInFinder)")
      }
      if ProcessInfo.processInfo.environment["MOUNTLY_FINDER_ROUNDTRIP"] == "gestures" {
        try await Self.finishGestureVolume(point, bridge: bridge, kind: p.kind)
      } else {
        try await Mount.detach(point, owner: bridge)
      }
      let counts = bridge.connections.statistics
      print(
        "LOOPBACK", p.kind.rawValue, "connections", counts.accepted,
        "requests", counts.requests, "eligible", counts.eligible, "peak", counts.peak)
      bridge.finishUnmount()
      let warnings = failures.withLock { $0 }
      #expect(warnings.isEmpty, "Unexpected save warnings from \(p.kind.rawValue): \(warnings)")
    }

    func transfer(_ source: URL, to folder: URL, usingFinder: Bool = true) async throws {
      let requested = [
        source.appending(path: "vazio.txt", directoryHint: .notDirectory),
        source.appending(path: "Amostra + #1.bin", directoryHint: .notDirectory),
        source.appending(path: "Árvore (1)", directoryHint: .isDirectory),
      ]
      let selected = try await transferURLs(requested)
      try #require(selected.map(\.path) == requested.map(\.path))
      if await FinderCommands.enabled, usingFinder {
        try await FinderCommands.copy(selected, to: folder, under: root)
      } else {
        for file in selected {
          try FileManager.default.copyItem(
            at: file, to: folder.appending(path: file.lastPathComponent))
        }
      }
      for file in selected {
        var directory: ObjCBool = false
        let copy = folder.appending(path: file.lastPathComponent)
        try #require(FileManager.default.fileExists(atPath: copy.path, isDirectory: &directory))
        try #require(directory.boolValue == file.hasDirectoryPath)
      }
    }

    func checkCreationDate(_ item: URL, _ label: String, expected: Int? = nil) throws {
      var attributes = stat()
      try #require(lstat(item.path, &attributes) == 0)
      let created = attributes.st_birthtimespec.tv_sec
      let modified = attributes.st_mtimespec.tv_sec
      print("COPY dates", label, "created", created, "modified", modified)
      #expect(modified > 0)
      #expect(created > 0, "Missing creation time on \(label)")
      if let expected {
        #expect(modified == expected, "Wrong modification time on \(label)")
        #expect(created == expected, "Wrong projected creation time on \(label)")
      }
    }

    func exerciseCopies() async throws {
      let timestamp = try String(contentsOf: root.appending(path: "CopyTime.txt"), encoding: .ascii)
      let minute = try #require(Int(timestamp))
      let manifest = try JSONDecoder().decode(
        [String: [String: Int64]].self,
        from: Data(contentsOf: root.appending(component: "CopySizes.json")))
      for (i, kind) in fixtureProviders.enumerated() {
        let next = fixtureProviders[(i + 1) % fixtureProviders.count]
        var from = try profile(kind, hidden: true, writable: false)
        // pyftpdlib emits UTC. The SFTP fixture follows the test Mac.
        if kind.usesFTP { from.listingTimeZone = "UTC" }
        let expected = kind.usesUnixListing ? minute : nil
        var to = try profile(next, hidden: true, writable: true)
        if next.usesFTP { to.listingTimeZone = "UTC" }
        try #require(to.canWrite)
        try await mounted(from) { source, _ in
          let remote = source.appending(path: "Remote", directoryHint: .isDirectory)
          let download = root.appending(
            path: "Download-" + kind.rawValue, directoryHint: .isDirectory)
          try await transfer(remote, to: download)
          for name in ["vazio.txt", "Amostra + #1.bin"] {
            try checkCreationDate(
              remote.appending(component: name), kind.rawValue, expected: expected)
            try checkCreationDate(download.appending(component: name), "Mac", expected: expected)
          }
          print("PASS copied", kind.rawValue, "to Mac")
          let sizes = try #require(manifest[next.rawValue])
          try #require(sizes.count == 6)
          let audit = FinderCopyAudit(expected: sizes)
          defer { audit.check(next) }
          try await Self.mounted(to, root: root, audit: audit) { destination, _ in
            for label in ["Upload", "Between"] {
              let input = root.appending(path: "Input", directoryHint: .isDirectory)
              let output = destination.appending(path: label, directoryHint: .isDirectory)
              let back = root.appending(
                component: "Readback-\(next.rawValue)-\(label)", directoryHint: .isDirectory)
              try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
              try await transfer(label == "Upload" ? input : remote, to: output)
              print("PASS copied", label == "Upload" ? "Mac" : kind.rawValue, "to", next.rawValue)
              // Check before listing the directory or starting another upload.
              // Either can refresh the size of an otherwise empty reservation.
              let original = label == "Upload" ? input : download
              for name in ["Amostra + #1.bin", "vazio.txt"] {
                var local = stat(), visible = stat()
                try #require(lstat(original.appending(component: name).path, &local) == 0)
                try #require(lstat(output.appending(component: name).path, &visible) == 0)
                if label == "Upload" { #expect(local.st_mtimespec.tv_sec == minute) }
                print(
                  "COPY size", next.rawValue, label, local.st_size, "mounted", visible.st_size,
                  "source date", local.st_mtimespec.tv_sec, "visible", visible.st_mtimespec.tv_sec)
                #expect(visible.st_size == local.st_size)
              }
              // The Finder and FileManager can consult different caches.
              try await transfer(output, to: back, usingFinder: label == "Between")
              for name in ["Amostra + #1.bin", "vazio.txt"] {
                let received = try Data(contentsOf: back.appending(component: name))
                let expected = try Data(contentsOf: original.appending(component: name))
                var after = stat()
                try #require(lstat(output.appending(component: name).path, &after) == 0)
                print(
                  "COPY readback", next.rawValue, label, "source", expected.count, "copied",
                  received.count, "mounted", after.st_size, "equal", received == expected)
                #expect(received.elementsEqual(expected))
                #expect(after.st_size == expected.count)
              }
            }
          }
        }
      }
    }

    func exerciseMetadata() async throws {
      let name = "Notas + #.txt"
      let bytes = Data("a document with Mac metadata".utf8)
      let input = root.appending(path: name)
      try bytes.write(to: input, options: .withoutOverwriting)
      try AttributeFixture.attach(input)
      for kind in fixtureProviders {
        let physical = root.appending(path: "Mac-" + kind.rawValue, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: false)
        let p = try profile(kind, hidden: true, writable: true)
        try await mounted(p) { point, _ in
          if await FinderCommands.enabled {
            try await FinderCommands.copy([input], to: point, under: root)
          } else {
            try FileManager.default.copyItem(at: input, to: point.appending(path: name))
          }
        }
        let reader = try profile(kind, hidden: true, writable: false)
        try await mounted(reader) { point, _ in
          let remote = point.appending(path: name)
          if await FinderCommands.enabled {
            try await FinderCommands.copy([remote], to: physical, under: root)
          } else {
            try FileManager.default.copyItem(at: remote, to: physical.appending(path: name))
          }
        }
        do {
          let local = physical.appending(path: name)
          try #require(try Data(contentsOf: local) == bytes)
          try AttributeFixture.verify(local)
          print("PASS Finder Mac metadata after remount", kind.rawValue)
        } catch { Issue.record(error, "Mac metadata for \(kind.rawValue)") }
      }
      try AttributeFixture.verify(input)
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
            if hidden {
              if kind == .s3 {
                try await Self.blockedLookup(point, bridge: bridge)
              } else {
                try await Self.inspectVolume(point, bridge: bridge)
              }
            }
          }
        }
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ROUNDTRIP_ROOT"] != nil))
  func finderRoundTripLab() async throws {
    let env = ProcessInfo.processInfo.environment
    let lab = try FinderRoundTrip(env)
    switch env["MOUNTLY_FINDER_ROUNDTRIP"] {
    case "spellings": try await lab.exerciseDirectorySpellings()
    case "source-paths": try await lab.copyFromDifferentDepths()
    case "gestures": try await lab.exerciseGestures()
    case "archive": try await lab.exerciseArchive()
    case "archive-suffix":
      for kind in fixtureProviders {
        try await lab.resumeExtraction(kind, inFlight: false)
        try await lab.resumeExtraction(kind, inFlight: true)
      }
    case "attachments": try await lab.exerciseAttachments()
    case "copy": try await lab.exerciseCopies()
    case "sequential": try await lab.exerciseSequentialWrites()
    case "return": try await lab.exerciseReturn()
    case "rename": try await lab.exerciseReturn(renaming: true)
    case "continuation":
      for kind in fixtureProviders {
        do { try await lab.exerciseContinuation(kind) } catch {
          Issue.record(error, "Read continuation on \(kind.rawValue)")
        }
      }
    case "package": try await lab.exercisePackages()
    case "package-race":
      for kind in fixtureProviders where kind != .s3 {
        do { try await lab.exercisePackageRaces(kind) } catch {
          Issue.record(error, "Package conflict on \(kind.rawValue)")
        }
      }
    case "document": try await lab.exerciseDocuments()
    case "document-tag-conflict":
      for kind in fixtureProviders {
        do { try await lab.exerciseAttributeConflicts(kind) } catch {
          Issue.record(error, "Attribute conflict on \(kind.rawValue)")
        }
      }
    case "document-tags": try await lab.exerciseTaggedDocuments()
    case "document-empty": try await lab.exerciseEmptyDocuments()
    case "document-interrupt":
      for kind in fixtureProviders {
        do { try await lab.exerciseInterruptedDocument(kind) } catch {
          Issue.record(error, "Interrupted save on \(kind.rawValue)")
        }
      }
    case "document-race":
      for kind in fixtureProviders {
        do { try await lab.exerciseDocumentRace(kind) } catch {
          Issue.record(error, "Concurrent safe save on \(kind.rawValue)")
        }
      }
    case "editor-race": try await lab.exerciseEditorRace()
    case "editor": try await lab.exerciseEditor()
    case "interrupted-copy": try await lab.interruptedCopy()
    case "occupied": try await lab.exerciseOccupied()
    case "actions": try await lab.exerciseActions()
    case "metadata": try await lab.exerciseMetadata()
    case "visibility": try await lab.exerciseVisibility()
    case "conflict", "flush", "move-failure":
      for kind in fixtureProviders {
        do {
          try await lab.exerciseNativeConflict(
            kind, late: env["MOUNTLY_FINDER_ROUNDTRIP"] != "conflict",
            moving: env["MOUNTLY_FINDER_ROUNDTRIP"] == "move-failure")
        } catch {
          Issue.record(error, "Native write on \(kind.rawValue)")
        }
      }
    case "companions":
      for kind in fixtureProviders {
        do { try await lab.exerciseCompanions(kind) } catch {
          Issue.record(error, "Metadata staging on \(kind.rawValue)")
        }
      }
    case "race":
      for kind in fixtureProviders {
        do {
          try await lab.exerciseContention(kind)
        } catch is ExpectationFailedError {
          continue
        } catch {
          Issue.record(error, "Concurrency on \(kind.rawValue)")
        }
      }
    default: Issue.record("Unknown Finder laboratory mode")
    }
  }
#endif
