#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    func exerciseDirectorySpellings() async throws {
      let p = try profile(.sftp, hidden: true, writable: false)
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
