import Foundation
import Testing

@testable import MountCore

@Test func expansionRequiresANewMap() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Expansion index"
  let image = try await LocalImage.build(Storage(Account(p)))
  let expanded = try image.expanded(label: p.name, to: .large)
  #expect(expanded.size > image.size)
  #expect(expanded.originals == image.originals)
  #expect(throws: Failure.self) { try expanded.expanded(label: p.name, to: .large) }
  #expect(throws: Failure.self) { try expanded.expanded(label: p.name, to: .standard) }
  for upgrading in [true, false] {
    #expect(throws: Failure.self) {
      try DiskExpansion.checkSpace(
        .standard, in: .temporaryDirectory, limit: 64 << 30, upgrading: upgrading)
    }
  }
  let bigger = try expanded.expanded(label: p.name, to: .extraLarge)
  #expect(bigger.size > expanded.size)
  #expect(bigger.originals == image.originals)
  #expect(throws: Failure.self) {
    try DiskExpansion.checkSpace(.large, in: .temporaryDirectory, limit: 1 << 30)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_EXPAND_PHASE"] != nil))
func expansionLaboratory() async throws {
  let env = ProcessInfo.processInfo.environment
  let fm = FileManager.default
  let root = URL(filePath: try #require(env["MOUNTLY_EXPAND_ROOT"]), directoryHint: .isDirectory)
  let disks = root.appendingPathComponent("disks")
  let journal = root.appendingPathComponent("Journals")
  let phase = try #require(env["MOUNTLY_EXPAND_PHASE"])
  let upgrade = env["MOUNTLY_FORMAT_UPGRADE"] == "1"
  let sizeClass: EditCapacity = upgrade ? .standard : phase == "larger" ? .extraLarge : .large
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ","))
  var p = Profile()
  p.kind = .s3
  p.host = "127.0.0.1"
  p.port = try #require(Int(ports[3]))
  p.user = "fixture"
  p.id = try #require(UUID(uuidString: env["MOUNTLY_EXPAND_ID"] ?? ""))
  p.name = "Expansion " + String(p.id.uuidString.prefix(6))
  p.bucket = "mountly-test"
  p.root = "expand/" + p.id.uuidString
  p.readOnly = false
  p.localEdits = true
  p.allowPlain = true
  p.hideLocalDisk = true
  p.autoUpload = true
  let account = Account(p, secret: phase == "prepare" ? "test-only" : "offline-invalid")
  let value = Data("87654321".utf8)
  let patchOffset: UInt64 = (1 << 20) - 3
  let folder = disks.appendingPathComponent(p.id.uuidString)
  let id = p.id
  let pending = journal.appendingPathComponent(id.uuidString)
  let rejection: @Sendable (DiskExpansion.Step) async throws -> Void = { step in
    if step == .replacing { throw CancellationError() }
  }

  switch phase {
  case "prepare", "reopen", "recheck":
    let client = try Storage(account)
    #if DEBUG || MOUNTLY_BENCH
      if upgrade && phase == "prepare" {
        try await EditSession.seedLegacyFixture(client, base: disks, journals: journal)
      }
    #endif
    let bridge = try await Bridge.editing(client, base: disks, journals: journal)
    try #require(bridge.image?.isHFS == (!upgrade || phase != "prepare"))
    let old = upgrade && phase == "prepare"
    #expect(bridge.legacyEditingDisk == old)
    let format = try await DiskExpansion.format(id, base: disks)
    #expect(format == (old ? .exfat : .hfs))
    let session = try #require(bridge.edits)
    let point = try await Mount.attach(bridge, base: root.appendingPathComponent("Views"))
    do {
      let same = point.appendingPathComponent("same.txt")
      let partial = point.appendingPathComponent("partial.bin")
      let moved = point.appendingPathComponent("Movido/ação.txt")
      let tagged = point.appendingPathComponent("Marcado.txt")
      let gone = point.appendingPathComponent("gone")
      let selection: Set<String> = ["same.txt", "left.txt", "gone", "partial.bin"]
      let empty = point.appendingPathComponent("empty")
      let size = try #require(
        try point.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity)
      if phase == "prepare" {
        #expect(abs(size - (32 << 30)) < 1 << 30)
        await #expect(throws: Failure.self) {
          try await DiskExpansion.run(
            account, to: sizeClass, upgrading: upgrade, base: disks, journals: journal)
        }
        try await session.saveOfflineSelection(name: "Project", paths: selection)
        try await session.saveOfflineSelection(name: "Empty file", paths: ["blank.txt"])
        try await session.prepareOffline(control: DownloadControl()) { _, _ in }
        try #require(try await session.offlinePlan().ready)
        let prior = try fm.attributesOfItem(atPath: same.path)[.modificationDate] as? Date
        try value.write(to: same)
        try fm.setAttributes([.modificationDate: try #require(prior)], ofItemAtPath: same.path)
        let changed = try FileHandle(forWritingTo: partial)
        try changed.seek(toOffset: patchOffset)
        try changed.write(contentsOf: value)
        try changed.close()
        if upgrade {
          // No event or draft hint. One change is visible only at subsecond
          // precision, the other has exactly the original size and mtime.
          for (name, delay) in [("tick.txt", 0.37), ("steady.txt", 0.0)] {
            let edited = point.appending(path: name)
            let date = try #require(
              fm.attributesOfItem(atPath: edited.path)[.modificationDate] as? Date)
            try value.write(to: edited)
            try fm.setAttributes(
              [.modificationDate: date.addingTimeInterval(delay)], ofItemAtPath: edited.path)
          }
          let visible = try await session.previewChanges()
          try #require(visible.contains { $0.path == "tick.txt" })
          #expect(!visible.contains { $0.path == "steady.txt" })
        }
        try await exerciseArchiveDates(in: point, export: root.appendingPathComponent("Dates"))
        try value.write(to: tagged)
        try AttributeFixture.attach(tagged)
        try fm.removeItem(at: gone)
        try fm.createDirectory(at: empty, withIntermediateDirectories: false)
        try fm.createDirectory(
          at: moved.deletingLastPathComponent(), withIntermediateDirectories: false)
        try fm.moveItem(at: point.appendingPathComponent("left.txt"), to: moved)
        let title = "com.apple.metadata:_kMDItemUserTags"
        let tag = try PropertyListEncoder().encode(["Pasta\n5"])
        try #require(
          tag.withUnsafeBytes {
            setxattr(empty.path, title, $0.baseAddress, tag.count, 0, XATTR_NOFOLLOW)
          } == 0)
        try value.write(to: point.appendingPathComponent(".hidden"))
        try session.drafts.register(["same.txt", "partial.bin", "Marcado.txt"])
      } else {
        let library = try await session.savedOfflineSelections()
        try #require(library.items.count == 2 && library.unreadable == 0)
        let project = try #require(library.items.first(where: { $0.name == "Project" }))
        let loaded = try await session.openOfflineSelection(project)
        #expect(loaded == selection && project.files == 3 && project.folders == 1)
        #expect(try await session.offlinePlan(selection: loaded).ready)
        let zero = try #require(library.items.first(where: { $0.name == "Empty file" }))
        #expect(try await session.openOfflineSelection(zero) == ["blank.txt"])
        print("PASS offline selections preserved across disk expansion", phase)
        let gib = upgrade ? 32 : phase == "reopen" ? 64 : 128
        #expect(abs(size - (gib << 30)) < 1 << 30)
        #expect(try Data(contentsOf: same) == value)
        #expect(try Data(contentsOf: moved) == Data("move me".utf8))
        #expect(try Data(contentsOf: tagged) == value)
        try AttributeFixture.verify(tagged)
        #expect(!fm.fileExists(atPath: gone.path))
        #expect(!fm.fileExists(atPath: point.appendingPathComponent("left.txt").path))
        #expect(try fm.contentsOfDirectory(atPath: empty.path).isEmpty)
        #expect(try MacMetadata.inspect(empty).contains(.tags))
        #expect(try Data(contentsOf: point.appendingPathComponent(".hidden")) == value)
        let left = point.appendingPathComponent("unchanged.bin")
        let expected = Data((0..<(256 * 8201)).map { UInt8(truncatingIfNeeded: $0) })
        #expect(try Data(contentsOf: left) == expected)
        var patched = Data(repeating: 80, count: (2 << 20) + 37)
        patched.replaceSubrange(Int(patchOffset)..<(Int(patchOffset) + value.count), with: value)
        #expect(try Data(contentsOf: partial) == patched)
        #expect(session.drafts.needsReview)
        var expectedDrafts: Set<String> = ["same.txt", "partial.bin", "Marcado.txt"]
        if upgrade {
          let preview = Set(try await session.previewChanges().map(\.path))
          for name in ["tick.txt", "steady.txt"] {
            #expect(try Data(contentsOf: point.appending(path: name)) == value)
            #expect(preview.contains(name))
            expectedDrafts.insert(name)
          }
        }
        #expect(Set(session.drafts.paths.keys) == expectedDrafts)
        let changes = try await session.review(compareContent: true)
        let paths = Set(changes.map(\.path))
        #expect(
          paths.isSuperset(of: ["same.txt", "partial.bin", "Marcado.txt", "Movido/ação.txt"]))
        #expect(!paths.contains("unchanged.bin"))
        if upgrade { #expect(paths.isSuperset(of: ["tick.txt", "steady.txt"])) }
        let marked = try #require(changes.first { $0.path == "Marcado.txt" })
        let package = try await session.archive(marked)
        try await package.save(to: root.appendingPathComponent(phase + "-from-disk.aar"))
        #expect(session.drafts.needsReview)
        try AttributeFixture.verify(tagged)
        #expect(await client.statistics().requests == 0)
        print("PASS remount offline with same-size edits, tags, fork, delete, move and queue")
      }
    } catch {
      try await Mount.ejectImage(point, owner: bridge)
      bridge.stop()
      throw error
    }
    try await Mount.ejectImage(point, owner: bridge)
    try await session.sealAfterEjection(point)
    bridge.stop()
    rmdir(point.path)
  case "reject":
    await #expect(throws: Failure.self) {
      try await DiskExpansion.run(
        account, to: sizeClass, upgrading: upgrade, base: disks, journals: journal, spaceLimit: 20)
    }
    try fm.createDirectory(at: pending, withIntermediateDirectories: true)
    try value.write(to: pending.appendingPathComponent("unconfirmed"))
    await #expect(throws: Failure.self) {
      try await DiskExpansion.run(
        account, to: sizeClass, upgrading: upgrade, base: disks, journals: journal)
    }
    try fm.removeItem(at: pending)
    await #expect(throws: CancellationError.self) {
      try await DiskExpansion.run(
        account, to: sizeClass, upgrading: upgrade, base: disks, journals: journal,
        progress: rejection)
    }
    print("PASS refused insufficient space and pending upload, cancelled before exchange")
  case "tamper", "pending":
    let extras = DiskExpansion.archive(id, base: disks)
    let existing = Set(try fm.contentsOfDirectory(atPath: extras.path))
    let marker = root.appendingPathComponent("reached-" + phase)
    do {
      _ = try await DiskExpansion.run(
        account, to: sizeClass, upgrading: upgrade, base: disks, journals: journal
      ) { step in
        if step == .replacing {
          let fm = FileManager.default
          let active = Set(try fm.contentsOfDirectory(atPath: extras.path)).subtracting(existing)
          let job = try #require(active.count == 1 ? active.first : nil)
          let files = extras.appendingPathComponent(job + "/Previous/" + id.uuidString)
          if phase == "tamper" {
            let cloned = files.appendingPathComponent("versions.plist")
            let handle = try FileHandle(forWritingTo: cloned)
            try handle.write(contentsOf: value)
            try handle.close()
          } else {
            try fm.createDirectory(at: pending, withIntermediateDirectories: true)
            try value.write(to: pending.appendingPathComponent("unconfirmed"))
          }
          try value.write(to: marker)
        }
      }
      Issue.record("A late change must prevent the exchange")
    } catch is Failure {
      #expect(try Data(contentsOf: marker) == value)
    }
    if phase == "pending" {
      #expect(try Data(contentsOf: pending.appendingPathComponent("unconfirmed")) == value)
      try fm.removeItem(at: pending)
    }
  case "stop":
    _ = try await DiskExpansion.run(
      account, to: sizeClass, upgrading: upgrade, base: disks, journals: journal
    ) { stage in
      if stage == .replacing {
        try Data("before exchange".utf8).write(to: root.appendingPathComponent("stopped"))
        _exit(81)
      }
    }
    Issue.record("Should have exited before exchange")
  case "commit", "larger":
    let receipt = try await DiskExpansion.run(
      account, to: sizeClass, upgrading: upgrade, base: disks, journals: journal)
    #expect(receipt.synchronized)
    #expect(receipt.prior.lastPathComponent == id.uuidString)
    #expect(receipt.prior.path != folder.path)
    try Data(receipt.prior.path.utf8).write(to: root.appendingPathComponent(phase + "-retained"))
  default: throw Failure("Invalid test phase")
  }
  try Data("verified".utf8).write(to: root.appendingPathComponent(phase))
}
