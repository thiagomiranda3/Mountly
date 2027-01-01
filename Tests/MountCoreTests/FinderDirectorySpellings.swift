#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    private func checkCombinedNames(_ profile: Profile) async throws {
      let names = ["Nota &\u{301} #1.txt", "Sinal <\u{301} + >\u{301}.txt", "Vizinho.txt"]
      let allNames = names + (0..<512).map { "Row-\($0)-&\u{301}.txt" }
      let client = try await NetworkVolume(Storage(Account(profile, secret: "test-only")))
      defer { client.stop() }
      let response = try await client.call(
        "PROPFIND", "Graphemes",
        [
          "Depth": "1", "User-Agent": "WebDAVFS/3.0.0",
        ])
      try #require(response.status == 207)
      // URLSession decodes the transfer before exposing it to the caller.
      // Check a complete multi-buffer body, including every href.
      try #require(response.data.count > 2 * 65536)
      let xml = String(decoding: response.data, as: UTF8.self)
      for spelling in ["Nota &amp;\u{301} #1.txt", "Sinal &lt;\u{301} + &gt;\u{301}.txt"] {
        let encoded = xml.contains(spelling)
        #expect(encoded, "Expected escaped display name \(spelling)")
      }
      let root = try #require(try Listing.document(response.data).rootElement())
      let rows = Listing.children(root, "response")
      try #require(rows.count == allNames.count + 1)
      let urls = try rows.map { row in
        let raw = try #require(Listing.value(row, "href").removingPercentEncoding)
        return Data(raw.utf8)
      }
      let rootPath = client.root.path + "/Graphemes/"
      let expected = [Data(rootPath.utf8)] + allNames.map { Data((rootPath + $0).utf8) }
      let sameURLs = Set(urls) == Set(expected)
      try #require(sameURLs)
      for (i, name) in names.enumerated() {
        let path = "Graphemes/" + name
        let reply = try await client.call("GET", path, ["User-Agent": "WebDAVFS/3.0.0"])
        #expect(reply.status == 200)
        #expect(reply.data == Data("Row \(i)".utf8))
      }
      // Hosted checks exercise the actual DAV response without mounting.
      // The release run also checks WebDAVFS enumeration and file reads.
      guard ProcessInfo.processInfo.environment["MOUNTLY_PATH_MOUNT"] == "1" else { return }
      try await mounted(profile) { point, _ in
        let folder = point.appending(path: "Graphemes", directoryHint: .isDirectory)
        let actual = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try #require(actual.count == allNames.count)
        let exact = Set(actual.map { Data($0.utf8) }) == Set(allNames.map { Data($0.utf8) })
        try #require(exact)
        for (i, name) in names.enumerated() {
          let item = folder.appending(component: name)
          #expect(try Data(contentsOf: item) == Data("Row \(i)".utf8))
        }
        print("PASS Finder reads XML punctuation with combining marks and its neighbor")
      }
    }

    func exerciseDirectorySpellings() async throws {
      let p = try profile(.sftp, hidden: true, writable: false)
      try await checkCombinedNames(p)
      let journal = root.appending(path: "journal")
      try Journal.prepareDirectory(for: p.id, base: journal)
      let owner = FinderReservations(profile: p, root: journal)
      let empty = root.appending(path: "Empty.bin")
      try Data().write(to: empty, options: .withoutOverwriting)
      let storage = try Storage(Account(p, secret: "test-only"))
      let bridge = try Bridge(storage, journalRoot: journal)
      defer { bridge.stop() }

      // The independent fixture stores one spelling per folder. Leave
      // another folder's genuine receipt there as a user-file control.
      for (folder, requested, count) in [
        ("Páginas", "Páginas".decomposedStringWithCanonicalMapping, 5001),
        ("Canções".decomposedStringWithCanonicalMapping, "Canções", 1),
      ] {
        try #require(!folder.utf8.elementsEqual(requested.utf8))
        func place(_ origin: String) throws -> String {
          let id = UUID()
          let proof = try #require(owner.issue(id, directory: origin))
          let name = FinderReservations.name(id, proof: proof)
          try Remote(Account(p, secret: "test-only")).call(
            p.url(folder.appendingRemote(name)), upload: empty)
          return name
        }
        let hidden = try place(folder)
        let other = try place(requested)
        storage.refresh()
        let first = try await bridge.search(requested, query: FinderReservations.prefix)
        try #require(first.total == count + 1 && first.entries.map(\.name) == [other])
        let cold = storage.transportHealth.operations
        for path in [folder, requested] {
          let raw = try await storage.list(path)
          try #require(raw.count == count + 2 && raw.contains { $0.name == hidden })
          let hit = try await bridge.search(path, query: FinderReservations.prefix)
          try #require(hit.entries.map(\.name) == [other])
          await #expect(throws: Failure.self) {
            try await bridge.finderPath(path.appendingRemote(hidden))
          }
          let local = try await bridge.finderPath(path.appendingRemote(other))
          try #require(try await bridge.remotePath(local) == path.appendingRemote(other))
          if count > FolderPages.limit {
            // The visible receipt sorts before the other files.
            for i in [0, 1998, 1999, 3998, 3999, 5000] {
              let name = String(format: "file-%04d", i)
              let start = (i + 1) / FolderPages.size * FolderPages.size
              let page = bridge.pages.name(start, count + 1)
              let item = path.appendingRemote(name)
              let shown = path.appendingRemote(page).appendingRemote(name)
              try #require(try await bridge.finderPath(item) == shown)
              try #require(try await bridge.remotePath(shown) == item)
              try #require(try await bridge.resolve(shown, browsing: true).path == item)
            }
          }
        }
        #expect(storage.transportHealth.operations == cold)
        print("PASS Finder spelling", count, "files, exact receipt only, no extra listings")
      }
    }
  }
#endif
