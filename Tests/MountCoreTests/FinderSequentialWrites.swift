#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    // Reproduce the Finder's streamed PUT without a Finder window or
    // Automation permission. Only operate on new files in the verified
    // writable test mount, never on an existing name or another volume.
    private func streamHandle(
      _ target: URL, length: Int, claim: Mount.Attachment
    ) throws -> FileHandle {
      let volume = try #require(claim.volume)
      try #require(volume.webDAV(claim.source, readOnly: false))
      let parent = Darwin.open(
        claim.directory.point.path, O_DIRECTORY | O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
      try #require(parent >= 0)
      defer { Darwin.close(parent) }
      var info = statfs()
      try #require(fstatfs(parent, &info) == 0)
      try #require(MountTable.identity(info) == volume)
      let name = target.lastPathComponent
      try #require(name == "Amostra + #1.bin" || name == "Outra.bin")
      let initial = Darwin.openat(
        parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      try #require(initial >= 0, "Test create failed \(errno)")
      try #require(Darwin.close(initial) == 0)
      let reopened = Darwin.openat(parent, name, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
      try #require(reopened >= 0)
      try #require(Darwin.close(reopened) == 0)
      // Finder attempts to replace the fresh reservation. Protection
      // must leave the very same empty test file in place.
      try #require(Darwin.unlinkat(parent, name, 0) == -1)
      let fd = Darwin.openat(parent, name, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
      try #require(fd >= 0, "Test reopen failed \(errno)")
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try #require(fstatfs(fd, &info) == 0)
      try #require(MountTable.identity(info) == volume)
      // WEBDAVIOC_WRITE_SEQUENTIAL = _IOW('z', 19, struct WebdavWriteSequential).
      var amount = UInt64(length)
      let mode =
        UInt(IOC_IN) | UInt(MemoryLayout<UInt64>.size) << 16
        | UInt(UInt8(ascii: "z")) << 8 | 19
      let result = ffsctl(fd, mode, &amount, 0)
      try #require(result == 0, "Sequential WebDAVFS test mode unavailable \(errno)")
      return handle
    }

    func exerciseSequentialWrites() async throws {
      let first = "Amostra + #1.bin"
      let second = "Outra.bin"
      let sample = try Data(contentsOf: root.appending(component: first))
      let other = try Data(contentsOf: root.appending(component: second))
      let split = 1 << 20
      try #require(sample.count > split && other.count > split)
      for kind in fixtureProviders {
        var p = try profile(kind, hidden: true, writable: true)
        p.protectFinderDeletes = true
        let audit = FinderCopyAudit(expected: [
          first: Int64(sample.count), second: Int64(other.count),
        ])
        try await Self.mounted(p, root: root, audit: audit) { point, bridge in
          try Mount.checkOwner(bridge, at: point)
          let claim = try #require(bridge.attachment.withLock { $0 })
          let one = point.appending(component: first)
          let two = point.appending(component: second)
          let writer = try streamHandle(one, length: sample.count, claim: claim)
          try writer.write(contentsOf: sample.prefix(split))
          let peer = try streamHandle(two, length: other.count, claim: claim)
          try peer.write(contentsOf: other)
          try peer.close()

          func checkCopy(_ source: URL, expected: Data) throws {
            var visible = stat()
            try #require(lstat(source.path, &visible) == 0)
            let output = root.appending(component: kind.rawValue + "-" + source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: output)
            let bytes = try Data(contentsOf: output)
            let item = try #require(audit.item(source.lastPathComponent))
            print(
              "STREAM", kind.rawValue, "original", expected.count, "visible", visible.st_size,
              "copied", bytes.count, "chunked", item.streams, item.history.joined(separator: ", "))
            #expect(item.protectedReservations == 1)
            #expect(item.streams == 1)
            #expect(item.complete)
            #expect(visible.st_size == expected.count)
            #expect(bytes.elementsEqual(expected))
          }

          // The first upload must survive the refresh for the peer. No
          // directory enumeration or additional PUT precedes either copy.
          try checkCopy(two, expected: other)
          try writer.write(contentsOf: sample.dropFirst(split))
          try writer.close()
          try checkCopy(one, expected: sample)
        }
      }
    }
  }
#endif
