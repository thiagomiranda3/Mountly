import Foundation
import Testing

@testable import MountCore

@Test func remotePathUnixListingSeparatesNamesAtAByteBoundary() throws {
  for line in ["-rw-r--r-- 1 me team", "-rw-r--r-- me team"] {
    for name in ["\u{301}note", " \u{301}note", " a b.txt", "É", "e\u{301}"] {
      let row = "\(line) 9 Dec 20 10:01 " + name + "\r\n"
      let entries = try Listing.unix(Data(row.utf8))
      #expect(entries.count == 1)
      #expect(entries.first?.name.utf8.elementsEqual(name.utf8) == true)
      #expect(entries.first?.size == 9)
    }
  }
  #expect(throws: Failure.self) {
    try Listing.checked([Entry(name: "café"), Entry(name: "cafe\u{301}")])
  }
}

@Test func remotePathCombiningMarkBelongsToTheFollowingName() throws {
  let path = "Docs/\u{301}sub/\u{301}note.txt"
  let parts = try pathParts(path)
  #expect(
    parts.map { Data($0.utf8) } == ["Docs", "\u{301}sub", "\u{301}note.txt"].map { Data($0.utf8) })
  #expect(parent(path).utf8.elementsEqual("Docs/\u{301}sub".utf8))
  #expect(!validComponent("Docs/\u{301}sub"))
  #expect(validComponent("\u{301}sub"))
  #expect(DiskEvents.eligible(path))
  var profile = Profile()
  profile.kind = .s3
  profile.host = "127.0.0.1"
  profile.bucket = "mountly-test"
  profile.root = "prefix"
  let url = try profile.url(path)
  #expect(url.hasSuffix("/mountly-test/prefix/Docs/%CC%81sub/%CC%81note.txt"))
  let reads = ReadActivity()
  reads.failed(path, error: Failure("test", 503))
  #expect(reads.interruption?.filename?.utf8.elementsEqual("\u{301}note.txt".utf8) == true)
  #expect(reads.interruption?.matches(path) == true)
}

@Test func remotePathDiskEventsKeepTheExactRelativeSpelling() throws {
  let suffix = "\u{301}folder/\u{301}cafe\u{301}.txt"
  for root in ["/Volumes/café/", "/Volumes/cafe\u{301}/"] {
    let path = try #require(("/Volumes/café/" + suffix).relativeLocalPath(to: root))
    #expect(path.utf8.elementsEqual(suffix.utf8))
    #expect(("/Volumes/café2/" + suffix).relativeLocalPath(to: root) == nil)
    #expect(("/Volumes/caf/" + suffix).relativeLocalPath(to: root) == nil)
  }
}

@Test func remotePathJournalUsesOnlyTheApprovedSpelling() async throws {
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: base) }
  var p = Profile()
  p.kind = .sftp
  p.readOnly = false
  let path = "Docs/\u{301}sub/\u{301}café.txt"
  let alias = "Docs/\u{301}sub/\u{301}cafe\u{301}.txt"
  let data = Data("unpublished".utf8)
  let journal = try Journal(
    profile: p, path: path, size: Int64(data.count), version: "", base: base)
  try data.write(to: journal.file)
  let hash = try fileDigest(journal.file)
  try journal.beginUpload(hash)
  #expect(path == alias && !path.utf8.elementsEqual(alias.utf8))
  #expect(throws: Failure.self) {
    try journal.saveLocations(profile: p, path: alias, replacing: true, content: hash)
  }
  let names = try journal.saveLocations(profile: p, path: path, replacing: true, content: hash)
  let loaded = try PendingUpload(folder: journal.folder)
  #expect(loaded.locations?.path.utf8.elementsEqual(path.utf8) == true)
  for name in [names.temporary, try #require(names.reservation), try #require(names.backup)] {
    #expect(parent(name).utf8.elementsEqual("Docs/\u{301}sub".utf8))
  }
  let recovery = try RecoveryPayload(folder: journal.folder, profile: p.id)
  #expect(recovery.name?.utf8.elementsEqual("\u{301}café.txt".utf8) == true)
  let target = base.appendingPathComponent("export")
  #expect(try await recovery.save(to: target))
  #expect(try Data(contentsOf: target) == data)
  #expect(try Data(contentsOf: journal.file) == data)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_PATH_TEST"] == "1"))
func remotePathRoundTrip() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  try #require(ports.count == fixtureProviders.count)
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  for (kind, port) in zip(fixtureProviders, ports) {
    do {
      var p = Profile()
      p.name = "PathTest"
      p.kind = kind
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      p.allowPlain = true
      p.readOnly = false
      p.root = "PathCases-" + kind.rawValue
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      }
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      let storage = try Storage(Account(p, secret: "test-only"))
      let output = root.appendingPathComponent(kind.rawValue + ".txt")
      let (resolved, previous) = try await storage.resolvedItem("Docs/café.txt")
      try #require(resolved.utf8.elementsEqual("Docs/cafe\u{301}.txt".utf8))
      let known = try #require(previous)
      try #require(known.name.utf8.elementsEqual("cafe\u{301}.txt".utf8))
      // A fresh listing resolves the supplied name to a different byte spelling.
      // The caller's pre-existing approval must not transfer to that destination.
      let wrong = try Journal(
        profile: p, path: "Docs/café.txt", size: 4, version: known.etag, base: root)
      let bytes = Data("test".utf8)
      try bytes.write(to: wrong.file)
      let digest = try fileDigest(wrong.file)
      try wrong.beginUpload(digest)
      do {
        try await storage.apply(
          .put(wrong.file, known), to: resolved, expected: digest, journal: wrong)
        Issue.record("Bound name mismatch accepted")
      } catch let error as Failure { #expect(error.status == 412) }
      let retained = try PendingUpload(folder: wrong.folder)
      #expect(try retained.hasVerifiedPayload())
      #expect(retained.locations == nil)
      #expect(try Data(contentsOf: wrong.file) == bytes)
      let entry = try await storage.stat("Docs/\u{301}note.txt")
      try #require(entry.name.utf8.elementsEqual("\u{301}note.txt".utf8))
      try await storage.download(
        "Docs/\u{301}note.txt", to: output, control: DownloadControl(),
        verifiedCopy: true
      ) { _, _ in }
      try #require(try Data(contentsOf: output) == Data("document".utf8))
      let nested = try await storage.stat("Docs/\u{301}sub/in.txt")
      try #require(nested.size == 6)
      try Data("updated document".utf8).write(to: output)
      try await storage.apply(.put(output, entry), to: "Docs/\u{301}note.txt")
      try Data("published".utf8).write(to: output)
      try await storage.apply(.put(output, nil), to: "Docs/\u{301}sub/new.txt")
      try await storage.apply(
        .move("Docs/\u{301}sub/\u{301}result.txt"), to: "Docs/\u{301}sub/new.txt", moveRoot: root.appending(path: "moves"))
      print("PASS Unicode read, verified copy, update, create and move", kind.rawValue)
      if env["MOUNTLY_PATH_MOUNT"] == "1" {
        try await writeThroughFinder(storage, logs: root.appendingPathComponent("bridge"))
      }
      if env["MOUNTLY_PATH_EDIT"] == "1" {
        try await writeThroughEditDisk(p, root: root)
      }
    } catch {
      Issue.record("Unicode \(kind.rawValue) failed: \(error)")
    }
  }
}

private func writeThroughFinder(_ storage: Storage, logs: URL) async throws {
  let bridge = try Bridge(storage, journalRoot: logs)
  defer { bridge.stop() }
  // A failed detach can never put a live mount inside recursive test cleanup.
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { rmdir(base.path) }
  let disk = try await Mount.attach(bridge, base: base)
  do {
    let folder = disk.appendingPathComponent("Docs", isDirectory: true)
    let marked = folder.appendingPathComponent("\u{301}note.txt")
    try #require(try Data(contentsOf: marked) == Data("updated document".utf8))
    let target = folder.appendingPathComponent("café.txt")
    try #require(try Data(contentsOf: target) == Data("unchanged spelling".utf8))
    let writer = try FileHandle(forUpdating: target)
    try writer.write(contentsOf: Data([33]))
    try writer.synchronize()
    try writer.close()
    try #require(try Data(contentsOf: target) == Data("!nchanged spelling".utf8))
  } catch {
    try await Mount.detach(disk)
    rmdir(disk.path)
    throw error
  }
  try await Mount.detach(disk)
  rmdir(disk.path)
  print("PASS native Finder volume Unicode update", storage.profile.kind.rawValue)
}

private func writeThroughEditDisk(_ original: Profile, root: URL) async throws {
  var p = original
  p.id = UUID()
  p.name = "Unicode-" + String(p.id.uuidString.prefix(8))
  p.localEdits = true
  p.hideLocalDisk = true
  if p.kind.usesFTP { p.exclusiveFTPWriter = true }
  let storage = try Storage(Account(p, secret: "test-only"))
  let bridge = try await Bridge.editing(
    storage, base: root.appendingPathComponent("edits"),
    journals: root.appendingPathComponent("journals"))
  defer { bridge.stop() }
  let edits = try #require(bridge.edits)
  let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { rmdir(base.path) }
  let disk = try await Mount.attach(bridge, base: base)
  do {
    try await edits.prepareOffline(control: DownloadControl()) { _, _ in }
    let files = [
      ("Docs/\u{301}sub/in.txt", "nested", "changed nested"),
      (
        "Docs/cafe\u{301}.txt",
        ProcessInfo.processInfo.environment["MOUNTLY_PATH_MOUNT"] == "1"
          ? "!nchanged spelling" : "unchanged spelling", "changed offline"
      ),
    ]
    for (path, old, new) in files {
      let url = disk.appendingPathComponent(path)
      try #require(try Data(contentsOf: url) == Data(old.utf8))
      try Data(new.utf8).write(to: url)
    }
    let changes = try await edits.review(compareContent: true)
    try #require(changes.count == files.count)
    for (path, _, _) in files {
      let change = try #require(changes.first { $0.path == path })
      let destination = try await edits.journalDestination(change)
      try #require(destination.utf8.elementsEqual(path.utf8))
      try await edits.publish(change)
    }
    #expect(try await edits.review(compareContent: true).isEmpty)
  } catch {
    try await Mount.ejectImage(disk, owner: bridge)
    rmdir(disk.path)
    throw error
  }
  try await Mount.ejectImage(disk, owner: bridge)
  try await edits.sealAfterEjection(disk)
  rmdir(disk.path)
  print("PASS local edit disk Unicode update", p.kind.rawValue)
}
