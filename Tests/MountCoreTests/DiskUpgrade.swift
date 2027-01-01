import Foundation
import Testing

@testable import MountCore

#if DEBUG
  @Test
  func diskFormatInspectionRejectsAmbiguousOrUnsealedNewMaps() async throws {
    let id = UUID()
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    let folder = root.appending(path: id.uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let url = folder.appending(path: "base.plist")
    let old = try LocalImage.directoryTestImage([], editing: true, legacy: true)
    let native = try LocalImage.directoryTestImage([], editing: true)
    func write(_ image: LocalImage, sealed: Bool?, checksum: Bool) throws {
      let value = ScratchEdit.Fixture(target: "offline", image: image, sealed: sealed)
      if checksum {
        try DiskState.write(value, to: url)
      } else {
        try PropertyListEncoder().encode(value).write(to: url, options: .atomic)
      }
    }
    try write(old, sealed: nil, checksum: false)
    #expect(try await DiskExpansion.format(id, base: root) == .unsealed)
    try write(old, sealed: true, checksum: false)
    await #expect(throws: Failure.self) { try await DiskExpansion.format(id, base: root) }
    try write(native, sealed: nil, checksum: true)
    await #expect(throws: Failure.self) { try await DiskExpansion.format(id, base: root) }
    try write(old, sealed: true, checksum: true)
    #expect(try await DiskExpansion.format(id, base: root) == .exfat)
    try write(native, sealed: true, checksum: true)
    #expect(try await DiskExpansion.format(id, base: root) == .hfs)
    struct Header: Encodable {
      let sealed = true
      let image: [String: [Int]]
    }
    for names in [
      ["extents", "hfsxV1"], ["hfsxV1", "hfsxFromExFATV1"], ["extents", "hfsxFromExFATV1"],
      ["futureFormat"],
    ] {
      let map = Dictionary(uniqueKeysWithValues: names.map { ($0, [Int]()) })
      try DiskState.write(Header(image: map), to: url)
      await #expect(throws: Failure.self) { try await DiskExpansion.format(id, base: root) }
    }
    let handle = try FileHandle(forWritingTo: url)
    try handle.write(contentsOf: Data("xxxx".utf8))
    try handle.close()
    await #expect(throws: Failure.self) { try await DiskExpansion.format(id, base: root) }
  }

  @Test(arguments: [false, true])
  func upgradingPreservesTheLegacyContainerAndRemoteProofs(_ container: Bool) throws {
    let entry = Entry(
      name: "Observed.bin", size: 3, modified: Date(timeIntervalSince1970: 1_710_550_357.5),
      etag: "v1")
    let source = try LocalImage.directoryTestImage(
      [entry], child: container, editing: true, legacy: true)
    try #require(!source.isHFS)
    #expect(throws: Failure.self) {
      try source.expanded(label: "Edit", to: .large, upgrading: true)
    }
    let upgraded = try source.expanded(label: "Edit", to: .standard, upgrading: true)
    let bytes = try PropertyListEncoder().encode(upgraded)
    let plist = try #require(
      PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
    #expect(plist["hfsxFromExFATV1"] != nil)
    #expect(plist["hfsxV1"] == nil && plist["extents"] == nil)
    let saved = try PropertyListDecoder().decode(LocalImage.self, from: bytes)
    let larger = try saved.expanded(label: "Edit", to: .large)
    for disk in [upgraded, saved, larger] {
      #expect(disk.isHFS && disk.exFATDates && disk.container == source.container)
      #expect(disk.originals == source.originals)
      #expect(disk.originals[entry.name]?.modified == entry.modified)
      #expect(throws: Failure.self) {
        try disk.expanded(label: "Edit", to: .standard, upgrading: true)
      }
    }
    let native = try LocalImage.directoryTestImage([entry], editing: true)
    #expect(native.isHFS && !native.exFATDates)
    #expect(throws: Failure.self) {
      try native.expanded(label: "Edit", to: .standard, upgrading: true)
    }
  }
#endif

#if DEBUG
  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_UPGRADE_TEST"] == "1"),
    arguments: [true, false])
  func mirrorLegacyDiskOntoANewFilesystem(_ child: Bool) async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let folder = root.appending(path: "Disks")
    let logs = root.appending(path: "Journals")
    let volumes = root.appending(path: "View")
    let items = (0..<1024).map {
      Entry(name: "item-\($0)", modified: Date(timeIntervalSince1970: 1710550357.5 + Double($0)))
    }
    let base = try LocalImage.directoryTestImage(items, child: child, editing: true, legacy: true)
    let hfs = try base.expanded(label: "Format", to: .standard, upgrading: true)
    let a = try ScratchEdit.create(base, in: folder, journal: logs)
    let b = try ScratchEdit.create(hfs, in: folder, journal: logs)
    let initial = try await ScratchEdit.attach(a, .newMap, in: volumes)
    let contents = Data(repeating: 3, count: 131_079)
    let stamped = "Café/Marcado.txt"
    let hidden = ".oculto-com-etiqueta.txt"
    do {
      let local = try await a.rootURL()
      let sample = local.appending(path: stamped)
      let dir = sample.deletingLastPathComponent()
      try fm.createDirectory(at: dir, withIntermediateDirectories: false)
      let attr = Data([11, 2, 6])
      try #require(
        attr.withUnsafeBytes {
          setxattr(dir.path, "org.mountly.example", $0.baseAddress, attr.count, 0, XATTR_NOFOLLOW)
        } == 0)
      try contents.write(to: sample, options: .withoutOverwriting)
      try AttributeFixture.attach(sample)
      let dot = local.appending(path: hidden)
      try contents.write(to: dot, options: .withoutOverwriting)
      try AttributeFixture.attach(dot)
      try fm.createDirectory(at: local.appending(path: "Vazia"), withIntermediateDirectories: false)
      try fm.moveItem(at: local.appending(path: "item-3"), to: local.appending(path: "Mudou"))
      try fm.removeItem(at: local.appending(path: "item-4"))
      try Data("alterado".utf8).write(to: local.appending(path: "item-5"))
    } catch {
      try await initial.close()
      throw error
    }
    try await initial.close()
    let original = try await ScratchEdit.attach(a, .source, in: volumes)
    var sidecars = [String: Data]()
    let receipt: Data
    do {
      let local = try await a.rootURL()
      for file in ["._Café", "Café/._Marcado.txt", "._" + hidden] {
        sidecars[file] = try Data(contentsOf: local.appending(path: file))
      }
      let updated = try await ScratchEdit.attach(b, .newMap, in: volumes)
      do {
        receipt = try ExpansionTree.mirror(
          original.point, owner: original.bridge, to: updated.point, targetOwner: updated.bridge,
          upgrade: await a.conversionReview())
        try #require(try ExpansionTree.digest(updated.point, owner: updated.bridge) == receipt)
      } catch {
        try await updated.close()
        throw error
      }
      try await updated.close()
    } catch {
      try await original.close()
      throw error
    }
    try await original.close()
    let reopened = try await ScratchEdit.attach(b, .verification, in: volumes)
    do {
      try #require(try ExpansionTree.digest(reopened.point, owner: reopened.bridge) == receipt)
      let local = try await b.rootURL()
      let item = local.appending(path: stamped)
      try #require(Data(contentsOf: item) == contents)
      try AttributeFixture.verify(item)
      let dot = local.appending(path: hidden)
      try #require(Data(contentsOf: dot) == contents)
      try AttributeFixture.verify(dot)
      var s = stat()
      try #require(lstat(dot.path, &s) == 0)
      #expect(s.st_mode & 0o777 == 0o600)
      #expect(s.st_flags & UInt32(UF_HIDDEN) != 0)
      for (key, value) in sidecars {
        try #require(Data(contentsOf: local.appending(path: key)) == value)
      }
      let names = try fm.contentsOfDirectory(atPath: local.path)
      #expect(names.contains("Vazia") && !names.contains("item-3") && !names.contains("item-4"))
      let changes = try await b.previewChanges()
      let paths = Set(changes.map(\.path))
      try #require(paths == Set([stamped, hidden, "Mudou", "item-5"]))
      try #require(setxattr(item.path, "test.changed", "a", 1, 0, XATTR_CREATE) == 0)
      #expect(try ExpansionTree.digest(reopened.point, owner: reopened.bridge) != receipt)
      let stats = await reopened.bridge.storage.statistics()
      try #require(stats.requests == 0 && stats.bytes == 0)
      print(
        "PASS converted disk", child,
        "tags fork, sidecars, renamed, deleted, edits and offline review")
    } catch {
      try await reopened.close()
      throw error
    }
    try await reopened.close()
    try fm.removeItem(at: root)
  }
#endif
