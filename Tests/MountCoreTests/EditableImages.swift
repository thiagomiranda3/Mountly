import Foundation
import Testing

@testable import MountCore

#if DEBUG || MOUNTLY_BENCH
  /// Mount disposable, sparse bases only. No account, original repository or
  /// replacement is installed. Production free-space checks are unchanged.
  struct ScratchEdit {
    let session: EditSession
    let bridge: Bridge
    let point: URL

    static func attach(_ session: EditSession, _ view: EditSession.ExpansionView, in root: URL)
      async throws -> Self
    {
      let bridge = try await session.expansionBridge(view)
      let point = try await Mount.attach(bridge, base: root)
      return Self(session: session, bridge: bridge, point: point)
    }

    func close() async throws {
      try await Mount.ejectImage(point, owner: bridge)
      defer { bridge.finishUnmount() }
      try await session.sealAfterEjection(point)
    }

    struct Fixture: Encodable {
      let target: String
      let image: LocalImage
      let sealed: Bool?
    }

    static func create(_ image: LocalImage, in root: URL, journal: URL) throws -> EditSession {
      var p = Profile()
      p.kind = .s3
      p.host = "127.0.0.1"
      p.port = 1
      p.allowPlain = true
      p.user = "test"
      p.bucket = "scratch"
      p.readOnly = false
      p.localEdits = true
      p.hideLocalDisk = true
      p.name = "Native-" + String(p.id.uuidString.prefix(8))
      let storage = try Storage(Account(p, secret: "fixture-only"))
      let session = try EditSession(storage: storage, base: root, journals: journal)
      try DiskState.write(
        Fixture(target: EditSession.diskTarget(p), image: image, sealed: true),
        to: root.appending(path: p.id.uuidString).appending(path: "base.plist"))
      return session
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_NATIVE_EDIT"] == "1"))
  func expandPrivateEditableImages() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let disks = root.appending(path: "Workspaces")
    let journal = root.appending(path: "Journals")
    let mounts = root.appending(path: "Volumes")
    for legacy in [false, true] {
      let wide = (0..<1024).map { Entry(name: "year-\($0).txt", size: 0) }
      let image = try LocalImage.directoryTestImage(
        wide, child: true, editing: true, legacy: legacy)
      let expanded = try image.expanded(label: "Scratch", to: .large)
      let a = try ScratchEdit.create(image, in: disks, journal: journal)
      let b = try ScratchEdit.create(expanded, in: disks, journal: journal)
      let primary = try await ScratchEdit.attach(a, .newMap, in: mounts)
      let content = Data(repeating: 97, count: 1_048_615)
      func verify(_ folder: URL) throws {
        let f = folder.appending(path: "Café/Marcado.txt")
        try AttributeFixture.verify(f)
        try #require(try Data(contentsOf: f) == content)
        try #require(!fm.fileExists(atPath: folder.appending(path: "year-0.txt").path))
        try #require(fm.fileExists(atPath: folder.appending(path: "renamed.txt").path))
        try #require(!fm.fileExists(atPath: folder.appending(path: "year-1.txt").path))
        let names = try fm.contentsOfDirectory(atPath: folder.path)
        try #require(Set(names).count == names.count && names.count == wide.count)
        if !legacy {
          var s = stat()
          try #require(lstat(f.path, &s) == 0 && s.st_mode & 0o777 == 0o640)
          try #require(try MacMetadata.inspect(f.deletingLastPathComponent()).contains(.attributes))
        }
      }
      do {
        let folder = try await a.rootURL()
        try #require(Mount.isImage(primary.point, hfs: !legacy))
        try await #require(throws: Failure.self) {
          try await Mount.ejectImage(primary.point, owner: nil)
        }
        try #require(try MountTable.contains(primary.point))
        try #require(try await a.previewChanges().isEmpty)
        try fm.moveItem(
          at: folder.appending(path: "year-0.txt"), to: folder.appending(path: "renamed.txt"))
        try fm.removeItem(at: folder.appending(path: "year-1.txt"))
        let dir = folder.appending(path: "Café")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let file = dir.appending(path: "Marcado.txt")
        try content.write(to: file, options: .withoutOverwriting)
        try AttributeFixture.attach(file)
        if !legacy {
          try #require(chmod(file.path, 0o640) == 0)
          try #require(setxattr(dir.path, "org.mountly.example", "123", 3, 0, XATTR_NOFOLLOW) == 0)
        }
        try verify(folder)
      } catch {
        try await primary.close()
        throw error
      }
      try await primary.close()
      let original = try await ScratchEdit.attach(a, .source, in: mounts)
      let expected: Data
      do {
        try verify(try await a.rootURL())
        let replacement = try await ScratchEdit.attach(b, .newMap, in: mounts)
        do {
          expected = try ExpansionTree.mirror(
            original.point, owner: original.bridge, to: replacement.point,
            targetOwner: replacement.bridge)
          try verify(try await b.rootURL())
        } catch {
          try await replacement.close()
          throw error
        }
        try await replacement.close()
      } catch {
        try await original.close()
        throw error
      }
      try await original.close()
      let checked = try await ScratchEdit.attach(b, .verification, in: mounts)
      do {
        try verify(try await b.rootURL())
        try #require(try ExpansionTree.digest(checked.point, owner: checked.bridge) == expected)
        try #require(
          try await b.previewChanges().contains(where: { $0.path == "Café/Marcado.txt" }))
        let stats = await checked.bridge.storage.statistics()
        try #require(stats.requests == 0 && stats.bytes == 0)
        print(
          "PASS mirrored and remounted", image.fileSystem,
          "tags, fork, rename, delete and 1024 files offline")
      } catch {
        try await checked.close()
        throw error
      }
      try await checked.close()
    }
    try fm.removeItem(at: root)
  }
#endif

#if DEBUG || MOUNTLY_BENCH
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PARALLEL_EDIT"] != nil))
  func parallelEditableDirectory() async throws {
    let env = ProcessInfo.processInfo.environment
    let count = try #require(env["MOUNTLY_PARALLEL_EDIT"].flatMap(Int.init))
    let repeats = try #require(Int(env["MOUNTLY_PARALLEL_ROUNDS"] ?? "6"))
    try #require((1024...200_000).contains(count) && (1...100).contains(repeats))
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let mounts = root.appending(path: "View")
    let items = (0..<count).map {
      Entry(
        name: String(format: "File-%06d.bin", $0), size: 0,
        modified: Date(timeIntervalSince1970: 1710550357.5 + Double($0)))
    }
    let image = try LocalImage.directoryTestImage(items, child: true, editing: true)
    try #require(image.isHFS && image.container != nil)
    let disk = try ScratchEdit.create(
      image, in: root.appending(path: "Edit"), journal: root.appending(path: "Journal"))
    let edit = try await ScratchEdit.attach(disk, .newMap, in: mounts)
    let probe = CatalogProbe()
    let index = count / 2
    let name = items[index].name
    let bytes = 65_537
    let current = items.enumerated().map { position, item in
      position == index ? Entry(name: item.name, size: Int64(bytes)) : item
    }
    let payload: @Sendable (Int) -> Data = { Data(repeating: UInt8($0), count: bytes) }
    let started = ContinuousClock.now
    do {
      let folder = try await disk.rootURL()
      try #require(try await disk.previewChanges().isEmpty)
      let file = folder.appending(path: name, directoryHint: .notDirectory)
      try payload(0).write(to: file)
      var overlap = 0
      for round in 1...repeats {
        let timings = try await withThrowingTaskGroup(
          of: (Int, ContinuousClock.Instant, ContinuousClock.Instant).self
        ) { group in
          for reader in 0..<6 {
            group.addTask {
              let begin = ContinuousClock.now
              try probe.list(
                folder, items: current, via: ["Foundation", "readdir", "bulk"][reader % 3],
                trial: (round - 1) * 6 + reader + 1)
              return (reader, begin, .now)
            }
          }
          group.addTask {
            let begin = ContinuousClock.now
            let changes = try await disk.previewChanges()
            guard changes.map(\.path) == [name] else { throw CheckedDirectory.incomplete }
            return (6, begin, .now)
          }
          group.addTask {
            let data = payload(round)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            let begin = ContinuousClock.now
            // Change contents in-place. The names and file lengths stay
            // constant so all six independent directory readers must agree.
            for offset in stride(from: 0, to: bytes, by: 1024) {
              try handle.write(contentsOf: data[offset..<min(offset + 1024, bytes)])
            }
            try handle.synchronize()
            return (7, begin, .now)
          }
          var results = [(Int, ContinuousClock.Instant, ContinuousClock.Instant)]()
          for try await item in group { results.append(item) }
          return results
        }
        let writer = try #require(timings.first { $0.0 == 7 })
        if timings.contains(where: { $0.0 < 6 && $0.1 < writer.2 && $0.2 > writer.1 }) {
          overlap += 1
        }
        try #require(try Data(contentsOf: file) == payload(round))
      }
      try #require(overlap > 0)
      print(
        "PASS editing", count, "readers", 6 * repeats, "reviews", repeats, "overlap", overlap,
        "time", ContinuousClock.now - started)
    } catch {
      try await edit.close()
      throw error
    }
    try await edit.close()
    let reopened = try await ScratchEdit.attach(disk, .verification, in: mounts)
    do {
      let folder = try await disk.rootURL()
      try probe.check(folder, items: current, trial: 0)
      try #require(try await disk.previewChanges().map(\.path) == [name])
      try #require(try Data(contentsOf: folder.appending(path: name)) == payload(repeats))
      let stats = await reopened.bridge.storage.statistics()
      try #require(stats.requests == 0 && stats.bytes == 0)
      print("PASS reloaded saved HFSX, exact final bytes and no origin requests")
    } catch {
      try await reopened.close()
      throw error
    }
    try await reopened.close()
    try fm.removeItem(at: root)
  }
#endif

#if DEBUG || MOUNTLY_BENCH
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_NATIVE_EDIT"] == "1"))
  func mountedEditRequiresIndependentFileAndRealParents() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let items = (0..<768).map { Entry(name: "Sample-\($0)") }
    let image = try LocalImage.directoryTestImage(items, editing: true)
    try #require(image.isHFS && image.container == nil)
    let disk = try ScratchEdit.create(
      image, in: root.appending(path: "Edit"), journal: root.appending(path: "Journal"))
    let edit = try await ScratchEdit.attach(disk, .newMap, in: root.appending(path: "View"))
    do {
      let folder = try await disk.rootURL()
      let normal = folder.appending(path: "Normal")
      let indirect = folder.appending(path: "Via link")
      let link = folder.appending(path: "Shared")
      let document = normal.appending(path: "Ledgers")
      try fm.createDirectory(at: normal, withIntermediateDirectories: false)
      let bytes = Data("original".utf8)
      try bytes.write(to: document)
      let starting = try await disk.review(only: "Normal/Ledgers")
      try #require(starting.count == 1)
      try fm.createSymbolicLink(atPath: indirect.path, withDestinationPath: "Normal")
      try await #require(throws: Failure.self) { try await disk.review(only: "Via link/Ledgers") }
      try fm.removeItem(at: indirect)
      try fm.linkItem(at: document, to: link)
      try await #require(throws: Failure.self) { try await disk.review(only: "Shared") }
      try await #require(throws: Failure.self) { try await disk.bindForReview(starting) }
      try fm.removeItem(at: link)
      try #require(try Data(contentsOf: document) == bytes)
      try #require(try await disk.review(only: "Normal/Ledgers").count == 1)
      let stats = await edit.bridge.storage.statistics()
      try #require(stats.requests == 0 && stats.bytes == 0)
      print(
        "PASS refused indirect parents, hard links and stale review without touching the original")
    } catch {
      try await edit.close()
      throw error
    }
    try await edit.close()
    try fm.removeItem(at: root)
  }
#endif
