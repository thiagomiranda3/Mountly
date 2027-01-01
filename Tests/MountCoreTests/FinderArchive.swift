#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// A separate process reads the mounted disk. It has no access to
    /// Mountly internals or the expected content on the fixture server.
    private func ditto(_ args: [String]) async throws {
      // ditto can exit zero after a failed chmod. Capture stderr in an
      // unlinked file so diagnostics cannot block extraction on a full pipe.
      let path = root.appending(component: "ditto-" + UUID().uuidString).path
      let fd = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      try #require(fd >= 0)
      let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? log.close() }
      try #require(unlink(path) == 0)
      let status: Int32 = try await withCheckedThrowingContinuation { finished in
        let child = Process()
        child.executableURL = URL(filePath: "/usr/bin/ditto")
        child.arguments = args
        child.standardError = log
        child.terminationHandler = { finished.resume(returning: $0.terminationStatus) }
        do { try child.run() } catch { finished.resume(throwing: error) }
      }
      try log.seek(toOffset: 0)
      let output = try log.read(upToCount: 2048) ?? Data()
      let detail = String(decoding: output, as: UTF8.self)
      try #require(status == 0 && output.isEmpty, "ditto \(args[0]) (\(status)) \(detail)")
    }

    private func archiveSource(
      _ kind: Provider, paged: Bool = false, test: (URL, Bridge) async throws -> Void
    )
      async throws
    {
      var p = try profile(kind, hidden: true, writable: false)
      p.localDisk = true
      p.hideLocalDisk = true
      p.largeCatalog = paged
      let storage = try Storage(Account(p, secret: "test-only"))
      let source = try await Bridge.local(storage, journalRoot: root.appending(path: "journal"))
      let point = try await Mount.attach(source, base: root.appending(path: "Volumes"))
      defer { source.stop() }
      do {
        try #require(source.image?.isHFS == true)
        let shown = try #require(try MountTable.volume(at: point))
        try #require(shown.kind == "hfs")
        let values = try point.resourceValues(forKeys: [
          .volumeIsReadOnlyKey, .volumeIsLocalKey, .volumeIsEjectableKey,
        ])
        try #require(
          values.volumeIsLocal == true && values.volumeIsReadOnly == true
            && values.volumeIsEjectable == true)
        let before = await storage.statistics()
        let folder = try await source.finderPath("Index")
        let list = try FileManager.default.contentsOfDirectory(
          atPath: point.appending(path: folder).path)
        let names = (0..<520).map { String(format: "sample-%04d.txt", $0) }
        try #require(list.sorted() == names)
        let after = await storage.statistics()
        try #require(after.requests == before.requests && after.bytes == before.bytes)
        try await test(point, source)
        #expect(source.imageConnections?.statistics.failed == 0)
      } catch { Issue.record(error, "Archive on \(kind.rawValue)") }
      try await Mount.ejectImage(point, owner: source)
      rmdir(point.path)
    }

    func exerciseArchive() async throws {
      for kind in fixtureProviders {
        let zip = "Cópia + #1.zip"
        let result = root.appending(path: "Archive-" + kind.rawValue)
        let out = try profile(kind, hidden: true, writable: true)
        // Compress straight from a read-only disk into a second writable
        // mount, then expand it on that volume with its normal file commands.
        try await mounted(out) { destination, _ in
          let archive = destination.appending(path: zip)
          try await archiveSource(kind) { point, bridge in
            let path = try await bridge.finderPath("Álbum")
            try await ditto([
              "-c", "-k", "--sequesterRsrc", "--keepParent", point.appending(path: path).path,
              archive.path,
            ])
          }
          try await ditto([
            "-x", "-k", archive.path, destination.appending(path: "Extract").path,
          ])
        }
        try #require(try !Journal.hasPending(out.id, base: root.appending(path: "journal")))
        // Rebuild the entire image to exclude both the upload cache and
        // the archive utility's earlier open handles.
        try await archiveSource(kind, paged: out.protectFinderDeletes == true) { point, bridge in
          let path = try await bridge.finderPath(zip)
          try await ditto(["-x", "-k", point.appending(path: path).path, result.path])
          let folder = try await bridge.finderPath("Extract/Álbum")
          try FileManager.default.copyItem(
            at: point.appending(path: folder), to: result.appending(path: "Returned"))
        }
        print("PASS archive remount", kind.rawValue)
      }
    }
  }
#endif
