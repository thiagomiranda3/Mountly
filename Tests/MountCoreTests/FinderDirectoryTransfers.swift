#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  @Test func finderSFTPQuotedNamesKeepTheirBytes() throws {
    var p = Profile()
    p.kind = .sftp
    p.root = "Mac's"
    let remote = Remote(Account(p, secret: "test-only"))
    let actual = try remote.sshArgument("a\"b \\c'\u{301}")
    let expected = "\"/Mac\\'s/a\\\"b \\\\c\\'\u{301}\""
    #expect(actual.utf8.elementsEqual(expected.utf8))
    for invalid in ["..", "a/../b", "\0", "a\nb", "a\rb", "x\t"] {
      #expect(throws: Failure.self) { try remote.sshArgument(invalid) }
    }
  }

  extension FinderRoundTrip {
    func transferItem(_ file: URL, into directory: URL) async throws {
      if await FinderCommands.enabled {
        try await FinderCommands.copy([file], to: directory, under: root)
      } else {
        try FileManager.default.copyItem(
          at: file, to: directory.appending(path: file.lastPathComponent))
      }
    }

    /// libcurl parses QUOTE arguments separately from the encoded upload URL.
    /// Exercise both paths with quotes, backslashes and a combining mark.
    private func checkSFTPNames(_ profile: Profile) throws {
      let remote = Remote(Account(profile, secret: "test-only"))
      let folder = "Origem d'hoje \"\\\u{301}\""
      let original = "De 'A' \\ \"x\u{301}\""
      let final = "Para \"B\" \u{301} 'fim' \\"
      let source = folder.appendingRemote(original)
      let target = folder.appendingRemote(final)
      let body = Data("quoted names stay distinct".utf8)
      let file = root.appending(path: "Quoted.bin")
      try body.write(to: file, options: .withoutOverwriting)
      try remote.mkdir(folder)
      try remote.call(profile.url(source), upload: file)
      let before = try #require(try remote.list(folder).first)
      try #require(before.name.utf8.elementsEqual(original.utf8))
      try remote.move(source, target, entry: before)
      let after = try #require(try remote.list(folder).first)
      try #require(after.name.utf8.elementsEqual(final.utf8))
      try #require(try remote.read(target, entry: after, at: 0, count: body.count) == body)
      try remote.delete(target, entry: after)
      let directory = try #require(try remote.list("").first { $0.name == folder })
      try remote.delete(folder, entry: directory)
    }

    /// The extra marker sorts before file-0000. If any one of reveal, lookup
    /// or search still uses the raw index, the last item on a page is lost.
    private func checkPages(_ profile: Profile) async throws {
      var p = profile
      p.root += "-pages"
      let journal = root.appending(path: "journal")
      try Journal.prepareDirectory(for: p.id, base: journal)
      let owner = FinderReservations(profile: p, root: journal)
      let transaction = UUID()
      let proof = try #require(owner.issue(transaction, directory: ""))
      let name = FinderReservations.name(transaction, proof: proof)
      let empty = root.appending(path: "Empty.bin")
      try Data().write(to: empty, options: .withoutOverwriting)
      try Remote(Account(p, secret: "test-only")).call(p.url(name), upload: empty)
      let storage = try Storage(Account(p, secret: "test-only"))
      let bridge = try Bridge(storage, journalRoot: journal)
      defer { bridge.stop() }
      let raw = try await storage.list("")
      try #require(raw.count == 5002 && raw.first?.name == name)
      let search = try await bridge.search("", query: "file-1999")
      try #require(search.total == 5001 && search.entries.map(\.name) == ["file-1999"])
      try #require(try await bridge.search("", query: name).entries.isEmpty)
      for i in [0, 1999, 2000, 3999, 4000, 5000] {
        let item = String(format: "file-%04d", i)
        let shown = try await bridge.finderPath(item)
        try #require(shown == bridge.pages.name(i - i % 2000, 5001) + "/" + item)
        try #require(try await bridge.remotePath(shown) == item)
        try #require(try await bridge.resolve(shown, browsing: true).path == item)
      }
      try #require(try await storage.stat(name).size == 0)
      print("PASS Finder 5001 items, six page boundaries and original server entry")
    }

    /// The same Finder operation can encode different copy controls
    /// depending on the local folder from which it starts. Reuse one
    /// hidden mount and check the complete server history after eject.
    func copyFromDifferentDepths() async throws {
      let sizes =
        Array(stride(from: 0, through: 768, by: 16)) + [56]
      var p = try profile(.s3, hidden: true, writable: true)
      p.protectFinderDeletes = true
      try await mounted(p) { destination, _ in
        for size in sizes {
          var parent = root.appending(path: "Input", directoryHint: .isDirectory)
          for start in stride(from: 0, to: size, by: 96) {
            parent.append(
              component: String(repeating: "a", count: min(96, size - start)),
              directoryHint: .isDirectory)
          }
          let item = parent.appending(component: "Caso-\(size)", directoryHint: .isDirectory)
          try FileManager.default.createDirectory(
            at: item.appending(component: "Vazia"), withIntermediateDirectories: true)
          let data = Data("fixture \(size)".utf8)
          let source = item.appending(component: "Nota.txt")
          try data.write(to: source, options: .withoutOverwriting)
          try await transferItem(item, into: destination)
          try #require(try Data(contentsOf: source) == data)
        }
      }
    }

    /// Copy a whole directory up and bring it back from a new, read-only
    /// mount. Include hidden user files as well as ordinary documents.
    func exerciseReturn(renaming: Bool = false) async throws {
      let name = "De volta"
      let item = root.appending(path: "Original/" + name, directoryHint: .isDirectory)
      for kind in fixtureProviders {
        let result = root.appending(path: "Returned-" + kind.rawValue, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: false)
        var write = try profile(kind, hidden: true, writable: true)
        write.protectFinderDeletes = true
        if kind == .sftp {
          try checkSFTPNames(write)
          try await checkPages(write)
        }
        // S3 has no single directory MOVE. Keep it as a copy-only control.
        let moving = renaming && kind != .s3
        let newName = "Novo nome #1"
        let returned = moving ? "Archive/" + newName : name
        try await mounted(write) { point, _ in
          try await transferItem(item, into: point)
          if moving {
            let uploaded = point.appending(path: name, directoryHint: .isDirectory)
            let named = try await renameFinderItem(uploaded, name: newName)
            let archive = point.appending(path: "Archive", directoryHint: .isDirectory)
            try await moveFinderItem(named, into: archive)
          }
        }
        let read = try profile(kind, hidden: true, writable: false)
        try await mounted(read) { point, _ in
          try await transferItem(
            point.appending(path: returned, directoryHint: .isDirectory), into: result)
        }
        print("RETURNED", kind.rawValue)
      }
    }
  }
#endif
