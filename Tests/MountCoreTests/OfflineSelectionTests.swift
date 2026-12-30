import Foundation
import Testing

@testable import MountCore

private struct SelectionLab: Sendable {
  let base: URL
  let directory: URL
  let store: OfflineSelectionStore
  let originals: [String: Entry] = [
    "Docs": Entry(name: "Docs", directory: true),
    "Docs/One": Entry(name: "One", size: 11),
    "Docs/ação.txt": Entry(name: "ação.txt", size: 2),
    "Empty": Entry(name: "Empty", directory: true),
    "Other": Entry(name: "Other", size: 0),
  ]
  var library: URL { directory.appending(path: OfflineSelectionStore.folder) }
  func record(_ name: String) -> URL {
    library.appending(path: OfflineSelectionStore.filename(name))
  }
  init() throws {
    let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let directory = base.appending(path: "Disk")
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    var state = stat()
    guard lstat(directory.path, &state) == 0 else { throw POSIXError(.ENOENT) }
    self.base = base
    self.directory = directory
    store = OfflineSelectionStore(
      directory: directory, anchor: CopyNode(state), profile: UUID(), target: "original")
  }
  func clean() { try? FileManager.default.removeItem(at: base) }
}

@Test func offlineListsAreLocalNamedShortcutsWithExactPaths() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let fm = FileManager.default
  let original = lab.directory.appending(path: "Originals")
  let draft = lab.directory.appending(path: "writes.shadow")
  try Data("saved".utf8).write(to: original)
  try Data("my edits".utf8).write(to: draft)
  let store = lab.store
  #expect(try store.list().items.isEmpty)
  #expect(!fm.fileExists(atPath: lab.library.path))
  for label in [
    "", "  ", ".", "a/b", "one\ntwo", "one\n", "\ttwo", "one\u{2028}two",
    String(repeating: "a", count: 81),
  ] {
    #expect(throws: Failure.self) {
      try store.save(name: label, paths: ["Other"], originals: lab.originals)
    }
  }
  #expect(throws: Failure.self) {
    try store.save(name: "None", paths: [], originals: lab.originals)
  }
  #expect(throws: Failure.self) {
    try store.save(name: "Unknown", paths: ["Missing"], originals: lab.originals)
  }
  let unicode = "Docs/ação.txt".decomposedStringWithCanonicalMapping
  #expect(throws: Failure.self) {
    try store.save(name: "Alias", paths: [unicode], originals: lab.originals)
  }
  #expect(!fm.fileExists(atPath: lab.library.path))
  let paths: Set<String> = ["Empty", "Docs", "Docs/ação.txt", "Docs/One"]
  let first = try store.save(name: "  Edição  ", paths: paths, originals: lab.originals)
  #expect(first.name == "Edição" && first.files == 2 && first.folders == 2 && first.count == 4)
  #expect(throws: Failure.self) {
    try store.save(
      name: "EDIÇÃO".decomposedStringWithCanonicalMapping, paths: ["Other"],
      originals: lab.originals)
  }
  let second = try store.save(name: "Block", paths: ["Other"], originals: lab.originals)
  let reopened = OfflineSelectionStore(
    directory: lab.directory, anchor: store.anchor, profile: store.profile, target: store.target)
  let list = try reopened.list()
  #expect(list.unreadable == 0 && list.items.map(\.id) == [second.id, first.id])
  #expect(try reopened.open(list.items[1], originals: lab.originals) == paths)
  try reopened.remove(first)
  #expect(try reopened.list().items.map(\.id) == [second.id])
  #expect(try Data(contentsOf: original) == Data("saved".utf8))
  #expect(try Data(contentsOf: draft) == Data("my edits".utf8))
  #expect(try reopened.open(second, originals: lab.originals) == ["Other"])
}

@Test func offlineListsReopenOnlyExactApprovedBytesAfterRemount() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let store = lab.store
  let paths: Set<String> = ["Docs/ação.txt", "Empty"]
  let item = try store.save(name: "Pasta de projetos", paths: paths, originals: lab.originals)
  let saved = try PropertyListEncoder().encode(item.reference)
  #expect(saved.count < 256)
  for term in [item.name, "Docs", "Empty"] {
    #expect(saved.range(of: Data(term.utf8)) == nil)
  }
  let reference = try PropertyListDecoder().decode(OfflineSelectionReference.self, from: saved)
  let next = OfflineSelectionStore(
    directory: lab.directory, anchor: store.anchor,
    profile: store.profile, target: store.target)
  let opened = try next.open(reference, originals: lab.originals)
  #expect(opened.item.id == item.id && opened.paths == paths && opened.item.name == item.name)
  let other = try store.save(name: "Archive", paths: ["Other"], originals: lab.originals)
  try Data("damaged".utf8).write(to: lab.record(other.name))
  // A corrupt, unrelated entry must not broaden or block this scope.
  #expect(try next.open(reference, originals: lab.originals).paths == paths)
  var missing = lab.originals
  missing["Empty"] = nil
  #expect(throws: Failure.self) { try next.open(reference, originals: missing) }
  let url = lab.record(item.name)
  let record = try DiskState.read(OfflineSelectionStore.Record.self, from: url)
  let changed = OfflineSelectionStore.Record(
    header: record.header, files: Data("Other\0".utf8), folders: record.folders)
  try DiskState.write(changed, to: url)
  let latest = try #require(try next.list().items.first)
  #expect(latest.id == item.id && latest.reference != reference)
  #expect(try next.open(latest, originals: lab.originals) == ["Other", "Empty"])
  #expect(throws: Failure.self) { try next.open(reference, originals: lab.originals) }
  try next.remove(latest)
  #expect(throws: Failure.self) { try next.open(reference, originals: lab.originals) }
  let replacement = try next.save(name: item.name, paths: paths, originals: lab.originals)
  #expect(replacement.id != item.id)
  #expect(throws: Failure.self) { try next.open(reference, originals: lab.originals) }
  #expect(try next.open(replacement.reference, originals: lab.originals).paths == paths)
}

@Test func offlineListsRejectForeignOrMalformedPreferences() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let store = lab.store
  let item = try store.save(name: "Projetos", paths: ["Docs"], originals: lab.originals)
  let encoded = try PropertyListEncoder().encode(item.reference)
  let raw = try PropertyListSerialization.propertyList(from: encoded, format: nil)
  for key in ["key", "seal"] {
    for value in [Data(), Data("../Other".utf8), Data(repeating: 0, count: 32)] {
      var changed = try #require(raw as? [String: Any])
      changed[key] = value
      let bytes = try PropertyListSerialization.data(
        fromPropertyList: changed, format: .binary, options: 0)
      let reference = try PropertyListDecoder().decode(OfflineSelectionReference.self, from: bytes)
      #expect(throws: Failure.self) { try store.open(reference, originals: lab.originals) }
    }
  }
  for (profile, target) in [(UUID(), store.target), (store.profile, "different")] {
    let wrong = OfflineSelectionStore(
      directory: lab.directory, anchor: store.anchor, profile: profile, target: target)
    #expect(throws: Failure.self) { try wrong.open(item.reference, originals: lab.originals) }
  }
  #expect(try store.open(item.reference, originals: lab.originals).paths == ["Docs"])
}

@Test func offlineListsRejectChangedTargetsAndPartialSelections() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let store = lab.store
  let s = try store.save(name: "Work", paths: ["Docs/ação.txt", "Empty"], originals: lab.originals)
  for (profile, target) in [(UUID(), store.target), (store.profile, "different")] {
    let other = OfflineSelectionStore(
      directory: lab.directory, anchor: store.anchor, profile: profile, target: target)
    let list = try other.list()
    #expect(list.items.isEmpty && list.unreadable == 1)
    #expect(throws: Failure.self) { try other.open(s, originals: lab.originals) }
    #expect(throws: Failure.self) { try other.remove(s) }
  }
  var changed = lab.originals
  changed.removeValue(forKey: "Empty")
  #expect(throws: Failure.self) { try store.open(s, originals: changed) }
  changed["Empty"] = Entry(name: "Empty", size: 0)
  #expect(throws: Failure.self) { try store.open(s, originals: changed) }
  changed = lab.originals
  let old = changed.removeValue(forKey: "Docs/ação.txt")
  changed["Docs/ação.txt".decomposedStringWithCanonicalMapping] = old
  #expect(throws: Failure.self) { try store.open(s, originals: changed) }
  try store.remove(s)
  let replacement = try store.save(name: "Work", paths: ["Other"], originals: lab.originals)
  #expect(throws: Failure.self) { try store.remove(s) }
  #expect(throws: Failure.self) { try store.open(s, originals: lab.originals) }
  #expect(try store.open(replacement, originals: lab.originals) == ["Other"])
}

@Test func offlineListsIsolateUnsealedDamagedAndLinkedRecords() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let store = lab.store
  let ok = try store.save(name: "Valid", paths: ["Docs"], originals: lab.originals)
  for issue in ["Unsealed", "Damaged", "Linked", "Alias", "Oversized", "OtherName"] {
    let item = try store.save(name: issue, paths: ["Other"], originals: lab.originals)
    let file = lab.record(issue)
    switch issue {
    case "Unsealed":
      let content = try Data(contentsOf: file)
      try content.write(to: file, options: .atomic)
    case "Damaged":
      let h = try FileHandle(forWritingTo: file)
      try h.seek(toOffset: 1)
      try h.write(contentsOf: Data([1]))
      try h.close()
    case "Linked":
      try FileManager.default.linkItem(at: file, to: lab.base.appending(path: "Keep"))
    case "Alias":
      try FileManager.default.removeItem(at: file)
      try FileManager.default.createSymbolicLink(at: file, withDestinationURL: lab.record("Valid"))
    case "Oversized":
      let handle = try FileHandle(forWritingTo: file)
      try handle.truncate(atOffset: UInt64(OfflineSelectionStore.byteLimit + 1))
      try handle.close()
    default:
      try FileManager.default.moveItem(at: file, to: lab.record("Renamed"))
    }
    #expect(throws: Failure.self) { try store.remove(item) }
    #expect(throws: Failure.self) { try store.open(item, originals: lab.originals) }
  }
  let list = try store.list()
  #expect(list.items.map(\.id) == [ok.id] && list.unreadable == 6)
  #expect(try store.open(ok, originals: lab.originals) == ["Docs"])
  #expect(try FileManager.default.contentsOfDirectory(atPath: lab.library.path).count == 7)
}

@Test func offlineListsRefuseRedirectionAndLeaveOtherFilesAlone() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let fm = FileManager.default
  let store = lab.store
  let item = try store.save(name: "Sprint", paths: ["Docs"], originals: lab.originals)
  let before = try Data(contentsOf: lab.record("Sprint"))
  let preserved = lab.base.appending(path: "Moved")
  try fm.moveItem(at: lab.library, to: preserved)
  try fm.createSymbolicLink(at: lab.library, withDestinationURL: preserved)
  #expect(throws: Failure.self) { try store.list() }
  #expect(throws: Failure.self) { try store.open(item, originals: lab.originals) }
  #expect(throws: Failure.self) { try store.remove(item) }
  #expect(throws: Failure.self) {
    try store.save(name: "Late", paths: ["Other"], originals: lab.originals)
  }
  try fm.removeItem(at: lab.library)
  try fm.moveItem(at: preserved, to: lab.library)
  #expect(try Data(contentsOf: lab.record("Sprint")) == before)
  try fm.moveItem(at: lab.directory, to: preserved)
  try fm.createDirectory(at: lab.directory, withIntermediateDirectories: false)
  #expect(throws: Failure.self) { try store.list() }
  #expect(throws: Failure.self) {
    try store.save(name: "Late", paths: ["Other"], originals: lab.originals)
  }
  #expect(try fm.contentsOfDirectory(atPath: lab.directory.path).isEmpty)
}

@Test func offlineListsDoNotOverwriteAConcurrentSaveOrRecreatedRecord() async throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let store = lab.store
  let winners = await withTaskGroup(of: SavedOfflineSelection?.self) { group in
    for i in 0..<12 {
      group.addTask {
        try? store.save(
          name: i.isMultiple(of: 2) ? "Work" : "work",
          paths: i.isMultiple(of: 2) ? ["Other"] : ["Docs"], originals: lab.originals)
      }
    }
    var items = [SavedOfflineSelection]()
    for await item in group { if let item { items.append(item) } }
    return items
  }
  try #require(winners.count == 1)
  let winner = winners[0]
  #expect(
    try store.open(winner, originals: lab.originals)
      == (winner.name == "Work" ? ["Other"] : ["Docs"]))
  #expect(try FileManager.default.contentsOfDirectory(atPath: lab.library.path).count == 1)
  try store.remove(winner)
  let replacement = try store.save(name: winner.name, paths: ["Docs/One"], originals: lab.originals)
  #expect(throws: Failure.self) { try store.remove(winner) }
  #expect(try store.open(replacement, originals: lab.originals) == ["Docs/One"])
}

@Test func offlineListsPreserveUnexpectedWritesDuringCommit() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let folder = try SelectedDirectory(lab.directory)
  let path = lab.directory.appending(path: "Test.plist")
  let fm = FileManager.default
  var other = Data()
  var tmp: URL?
  var checks = 0
  #expect(throws: Failure.self) {
    try DiskState.create(
      ["example"], at: path, relativeTo: folder.handle.fileDescriptor, maximumBytes: 512
    ) {
      checks += 1
      if checks == 2 {
        let staged = try #require(
          try fm.contentsOfDirectory(at: lab.directory, includingPropertiesForKeys: nil).first)
        tmp = staged
        other = try Data(repeating: 65, count: Data(contentsOf: staged).count)
        let writer = try FileHandle(forWritingTo: staged)
        try writer.write(contentsOf: other)
        try writer.close()
      }
    }
  }
  #expect(!fm.fileExists(atPath: path.path))
  let staged = try #require(tmp)
  #expect((try? Data(contentsOf: staged)) == other)
}

@Test func offlineListsDiscardPrivateStagingAfterInterruption() async throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let fm = FileManager.default
  let folder = try SelectedDirectory(lab.directory)
  let path = lab.directory.appending(path: "Test.plist")
  let held = lab.base.appending(path: "Before")
  let token = Data("other writer".utf8)
  let work = Task {
    var checks = 0
    try DiskState.create(
      ["a"], at: path, relativeTo: folder.handle.fileDescriptor, maximumBytes: 512
    ) {
      checks += 1
      if checks == 2 { withUnsafeCurrentTask { $0?.cancel() } }
    }
  }
  await #expect(throws: CancellationError.self) { try await work.value }
  #expect(try fm.contentsOfDirectory(atPath: lab.directory.path).isEmpty)
  #expect(throws: POSIXError.self) {
    try DiskState.create(["a"], at: path, relativeTo: folder.handle.fileDescriptor, maximumBytes: 1)
    {}
  }
  var checks = 0
  #expect(throws: Failure.self) {
    try DiskState.create(
      ["a"], at: path, relativeTo: folder.handle.fileDescriptor, maximumBytes: 512
    ) {
      checks += 1
      if checks == 2 {
        try fm.moveItem(at: lab.directory, to: held)
        try fm.createDirectory(at: lab.directory, withIntermediateDirectories: false)
        try token.write(to: path, options: .withoutOverwriting)
      }
      try folder.validate()
    }
  }
  #expect(try fm.contentsOfDirectory(atPath: held.path).isEmpty)
  #expect(try Data(contentsOf: path) == token)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_OFFLINE_SCALE"] == "1"))
func offlineListsInLargeIndex() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let store = lab.store
  var index = lab.originals
  for n in 0..<100_000 {
    let name = "Asset-\(n).raw"
    index["Archive/" + name] = Entry(name: name, size: 1)
  }
  for selection: Set<String> in [["Docs"], Set(index.keys)] {
    let before = try ProcessSample()
    let start = ContinuousClock.now
    let name = "Work \(selection.count)"
    let item = try store.save(name: name, paths: selection, originals: index)
    let written = ContinuousClock.now
    let table = try store.list()
    let listed = ContinuousClock.now
    let restored = try store.open(item, originals: index)
    let opened = ContinuousClock.now
    let after = try ProcessSample()
    try #require(restored == selection && table.items.contains(where: { $0.id == item.id }))
    let size = try lab.record(name).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
    print(
      "OFFLINE_LISTS", selection.count, "save", start.duration(to: written), "list",
      written.duration(to: listed),
      "open", listed.duration(to: opened), "disk", size, "memory",
      Int64(after.memory) - Int64(before.memory))
  }
}

@Test func offlineListsRejectInvalidPathDataWithoutOpeningASubset() throws {
  let lab = try SelectionLab()
  defer { lab.clean() }
  let store = lab.store
  let item = try store.save(name: "Data", paths: ["Other"], originals: lab.originals)
  let file = lab.record(item.name)
  let header = try DiskState.read(OfflineSelectionStore.Record.self, from: file).header
  for raw in [
    Data(), Data([0]), Data([255, 0]), Data("Other".utf8), Data("Other\0Extra\0".utf8),
    Data("Docs\0".utf8),
  ] {
    try DiskState.write(
      OfflineSelectionStore.Record(header: header, files: raw, folders: Data()), to: file)
    let candidate = try #require(store.list().items.first)
    #expect(throws: Failure.self) { try store.open(candidate, originals: lab.originals) }
  }
  let doubled = OfflineSelectionStore.Header(
    version: 1, profile: store.profile, target: store.target, id: UUID(), name: item.name, files: 2,
    folders: 0)
  try DiskState.write(
    OfflineSelectionStore.Record(
      header: doubled, files: Data("Other\0Other\0".utf8), folders: Data()), to: file)
  let candidate = try #require(store.list().items.first)
  #expect(throws: Failure.self) { try store.open(candidate, originals: lab.originals) }
  #expect(throws: Failure.self) { try store.remove(item) }
}

#if DEBUG
  // Hold the per-profile file queue until the real volume has gone away.
  // No extra mounts, timers in the app, or network disconnects are required.
  func queueOfflineChangesBeforeEject(
    _ session: EditSession, profile: UUID
  ) async throws -> @Sendable () async throws -> Void {
    let original = try await session.saveOfflineSelection(name: "Keep", paths: ["Top"])
    let folder = await session.directory.appending(path: OfflineSelectionStore.folder)
    let path = folder.appending(path: OfflineSelectionStore.filename(original.name))
    let expected = try Data(contentsOf: path)
    let gate = StalledIO()
    var waiting = true
    defer { if waiting { gate.release() } }
    let (started, begin) = AsyncStream<Void>.makeStream()
    let first = Task {
      defer { begin.finish() }
      return try await RecoveryIO.perform(for: profile) {
        begin.yield()
        return gate.hold()
      }
    }
    var ready = started.makeAsyncIterator()
    try #require(await ready.next() != nil)
    func queue(_ body: @escaping @Sendable () async throws -> Void) async throws -> Task<
      Void, Error
    > {
      let (pending, signal) = AsyncStream<Void>.makeStream()
      let task = Task {
        defer { signal.finish() }
        try await RecoveryTurns.$queued.withValue({ signal.yield() }) { try await body() }
      }
      var queued = pending.makeAsyncIterator()
      try #require(await queued.next() != nil)
      return task
    }
    let remove = try await queue { try await session.removeOfflineSelection(original) }
    let save = try await queue {
      try await session.saveOfflineSelection(name: "After", paths: ["Top"])
    }
    let cancelled = try await queue {
      try await session.saveOfflineSelection(name: "Cancelled", paths: ["Top"])
    }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    waiting = false
    return { () async throws -> Void in
      gate.release()
      #expect(try await first.value)
      await #expect(throws: Failure.self) { try await remove.value }
      await #expect(throws: Failure.self) { try await save.value }
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: folder.path) == [path.lastPathComponent]
      )
      #expect((try? Data(contentsOf: path)) == expected)
    }
  }
#endif
