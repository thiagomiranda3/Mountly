import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

/// Use the two independent clients from offlineVersionsMounted. The
/// editable disk has a third version that must not enter any export.
func exportOfflineChanges(
  _ report: OfflineVersionReport, storage: Storage, folder: URL,
  remote: Data, original: Data
) async throws {
  let manager = FileManager.default
  let batch = try #require(report.batch)
  let kind = storage.profile.kind
  #expect(batch.count == (kind == .s3 ? 2 : 3))
  #expect(batch.compared == (kind == .s3 ? 1 : 0))
  #expect(batch.omitted == 0)
  let artifacts = folder.appending(path: "Differences", directoryHint: .isDirectory)
  try manager.createDirectory(at: artifacts, withIntermediateDirectories: false)
  let parent = try await LocalCopyFolder.inspect(artifacts)
  func save(
    _ name: String, control: DownloadControl = DownloadControl(),
    progress: @escaping @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws -> URL {
    let dest = artifacts.appending(path: name)
    let approval = CopyApproval(
      dest, in: parent, from: storage, generation: storage.sessionGeneration)
    try await batch.save(
      from: storage, to: dest, approval: approval, control: control, progress: progress)
    return dest
  }
  func verify(_ destination: URL) throws {
    let top = destination.appending(path: "Top")
    #expect(try manager.contentsOfDirectory(atPath: destination.path) == ["Top"])
    #expect(
      try manager.contentsOfDirectory(atPath: top.path).sorted()
        == batch.files.compactMap(\.path.remoteName).sorted())
    for file in batch.files {
      let copied = try Data(contentsOf: destination.appending(path: file.path))
      #expect(copied == (file.path.hasPrefix("Top/Mountly-backup-") ? original : remote))
    }
    #expect(!manager.fileExists(atPath: FolderCopy.staging(destination).path))
  }
  let before = await storage.statistics()
  let completed = try await save("Complete")
  let after = await storage.statistics()
  #expect(after.bytes - before.bytes == batch.estimatedBytes)
  try verify(completed)
  await #expect(throws: Failure.self) { _ = try await save("Complete") }
  #expect(await storage.statistics().requests == after.requests)
  try verify(completed)

  let interruption = DownloadControl()
  await #expect(throws: CancellationError.self) {
    _ = try await save("Resume", control: interruption) { done, _ in
      if done > 0 { interruption.cancel() }
    }
  }
  let next = artifacts.appending(path: "Resume")
  #expect(!manager.fileExists(atPath: next.path))
  let partial = FolderCopy.staging(next).appending(path: "contents/Top/Added.txt")
  #expect(try Data(contentsOf: partial) == remote)
  let resumed = try await save("Resume")
  try verify(resumed)
  print(
    "PASS nested server differences, exact traffic, collision and resumption", kind.rawValue,
    batch.estimatedBytes)
}

private func batchFile(
  _ path: String, from storage: Storage, size: Int64 = 17, value: UInt8? = nil,
  finding: OfflineVersionReport.Finding = .changed
) throws -> OfflineVersionReport.Row {
  let entry = Entry(
    name: try #require(path.remoteName), size: size, modified: .distantPast, etag: "\"v1\"")
  let digest = value.map { Data(SHA256.hash(data: Data(repeating: $0, count: Int(size)))) }
  let server = try #require(
    OfflineServerCopy(path: path, entry: entry, digest: digest, origin: storage.currentSession))
  return .init(path: path, finding: finding, otherName: nil, serverCopy: server)
}

private func batchStorage(_ mode: String, port: Int = 1, limited: Bool = false) throws -> Storage {
  var p = Profile()
  p.name = "Differences"
  p.kind = .dav
  p.host = "127.0.0.1"
  p.port = port
  p.root = "differences-" + mode
  p.allowPlain = true
  if limited { p.bandwidth = 4096 }
  p.saveBattery = false
  return try Storage(Account(p))
}

@Test func offlineBatchSelectsOnlyFilesWithAConcreteDifference() throws {
  let storage = try batchStorage("selection")
  let rows =
    try OfflineVersionReport.Finding.allCases.enumerated().map { i, finding in
      try batchFile(
        "Docs/\(i)", from: storage, size: 11, value: finding == .differentBytes ? 66 : nil,
        finding: finding)
    } + [.init(path: "Empty", finding: .added, otherName: nil, serverCopy: nil)]
  let all = try #require(try OfflineServerBatch(rows: rows, origin: storage.currentSession))
  #expect(all.count == 3 && all.compared == 1 && all.omitted == rows.count - 3)
  #expect(all.size == 33 && all.estimatedBytes == 55)
  var choice = OfflineBatchChoice(all)
  choice.selectAll(false)
  #expect(choice.count == 0 && choice.size == 0 && choice.estimatedBytes == 0)
  #expect(throws: Failure.self) { try choice.selected() }
  for i in [-1, 2, 0, 2, 99] { choice.set(i, enabled: true) }
  #expect(
    choice.count == 2 && choice.compared == 1 && choice.size == 22 && choice.estimatedBytes == 33)
  let saved = try choice.selected()
  #expect(saved.files.map(\.path) == [all.files[0].path, all.files[2].path])
  let root = URL.temporaryDirectory.appending(path: "test")
  let selected = try saved.manifest(storage, to: root)
  #expect(selected.plan.directories == ["", "Docs"])
  #expect(selected.plan.bytes == 22)
  try selected.check([Entry(name: "Docs", directory: true)], in: "")
  try selected.check(all.files.map(\.entry), in: "Docs")
  #expect(throws: Failure.self) {
    try selected.check([Entry(name: "docs", directory: true)], in: "")
  }
  #expect(throws: Failure.self) { try selected.check([all.files[0].entry], in: "Docs") }
  choice.selectAll(true)
  choice.set(1, enabled: false)
  let again = try choice.selected().manifest(storage, to: root)
  #expect(again.plan.identity == selected.plan.identity)
  #expect(try all.manifest(storage, to: root).plan.identity != selected.plan.identity)
  let huge = try batchFile("huge", from: storage, size: Int64.max / 2)
  #expect(try OfflineServerBatch(rows: [huge, rows[0]], origin: storage.currentSession) == nil)
  storage.resetSession()
  #expect(throws: Failure.self) { try saved.validate(storage) }
}

@Test func offlineBatchRejectsPathCollisionsAndMixedSources() throws {
  let first = try batchStorage("source")
  let second = try batchStorage("source")
  let destination = URL.temporaryDirectory.appending(path: "new")
  let row = try batchFile("Docs/Note.txt", from: first)
  #expect(throws: Failure.self) {
    try OfflineServerBatch(
      rows: Array(repeating: row, count: 200_001), origin: first.currentSession)
  }
  for path in [
    "Docs/Note.txt", "Docs/note.txt", "DOCS/Other", "Docs", "Docs/Note.txt/Other", "../escape",
    "path//name", "/absolute",
  ] {
    let batch = try #require(
      try OfflineServerBatch(
        rows: [row, batchFile(path, from: first)], origin: first.currentSession))
    #expect(throws: Failure.self) { try batch.manifest(first, to: destination) }
  }
  let mixed = try #require(
    try OfflineServerBatch(
      rows: [row, batchFile("Other", from: second)], origin: first.currentSession))
  #expect(throws: Failure.self) { try mixed.manifest(first, to: destination) }
  #expect(throws: Failure.self) { try mixed.manifest(second, to: destination) }
}

@Test func offlineBatchFindsPathsAcrossPagesWithoutChangingProofOrBudget() async throws {
  let storage = try batchStorage("picker")
  let names = [
    "Fotos/A.JPG", "B.txt", "Catálogo/Árvore.txt", "Fotos/B.jpg", "X.txt",
    "Fotos/C.jpg", "Fotos/D.jpg", "Fotos/E.jpg", "Fotos/F.jpg", "Fotógrafo.jpg",
  ]
  let rows = try names.enumerated().map { index, path in
    try batchFile(path, from: storage, size: Int64(index + 1), value: index == 2 ? 65 : nil)
  }
  let batch = try #require(try OfflineServerBatch(rows: rows, origin: storage.currentSession))
  let all = OfflineBatchPicker(OfflineBatchChoice(batch))
  let query = try await all.filtered(by: "  FOTOS/ ", checkedOnly: false)
  #expect(query.count == 6 && query.marked == 6 && query.hidden == 4)
  #expect(query.index(at: -1) == nil && query.index(at: 6) == nil)
  #expect(query.index(at: 5) == 8 && query.export == nil)
  var subset = try await query.applying(.only)
  let first = try #require(subset.export)
  #expect(first.count == 6 && first.size == 35 && first.estimatedBytes == 70)
  // A delayed toggle from a different page must not affect a replacement row.
  subset.set(3, at: 0, enabled: false)
  #expect(subset.marked == 6)
  subset.set(8, at: 5, enabled: false)
  #expect(subset.marked == 5 && subset.choice.size == 26)
  let tree = try await subset.filtered(by: "logo/ArVoRe", checkedOnly: false)
  #expect(tree.count == 1 && tree.hidden == 5 && tree.marked == 0)
  let added = try await tree.applying(.include)
  #expect(added.export == nil && added.hidden == 5 && added.choice.size == 29)
  let visible = try await added.filtered(by: "", checkedOnly: true)
  let selected = try #require(visible.export).selected()
  #expect(selected.files.map(\.path) == [0, 2, 3, 5, 6, 7].map { names[$0] })
  #expect(selected.estimatedBytes == 55 && selected.compared == 1)
  #expect(selected.files[1] === batch.files[2])
  let removed = try await added.applying(.exclude)
  #expect(removed.choice.count == 5 && removed.hidden == 5 && removed.marked == 0)
  let empty = try await removed.filtered(by: "Arvore", checkedOnly: true)
  #expect(empty.count == 0 && empty.export == nil)
  let preserved = try await empty.applying(.only)
  #expect(preserved.choice.count == 5)
  let accent = try await all.filtered(by: "FOTÓGRAFO", checkedOnly: false)
  #expect(accent.count == 1 && accent.index(at: 0) == 9)
  #expect(first.includes(8))
  #expect(try first.selected().files.count == 6)
  #expect(all.choice.count == 10 && all.choice.size == 55)
  storage.resetSession()
  #expect(throws: Failure.self) { try selected.validate(storage) }
}

@Test func offlineBatchFilteringCancelsAndDoesNotExposeHiddenFiles() async throws {
  let storage = try batchStorage("picker")
  let rows = try (0..<10).map { try batchFile("Files/\($0).txt", from: storage) }
  let batch = try #require(try OfflineServerBatch(rows: rows, origin: storage.currentSession))
  let all = OfflineBatchPicker(OfflineBatchChoice(batch))
  let filtered = try await all.filtered(by: "Files/1", checkedOnly: true)
  let cancelled = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    await #expect(throws: CancellationError.self) { try await filtered.applying(.only) }
    await #expect(throws: CancellationError.self) {
      try await filtered.filtered(by: "", checkedOnly: false)
    }
  }
  await cancelled.value
  var visible = filtered
  visible.set(1, at: 0, enabled: false)
  #expect(visible.count == 0 && visible.marked == 0 && visible.hidden == 9 && visible.export == nil)
  var restored = try await visible.filtered(by: "", checkedOnly: true)
  restored.set(9, at: 8, enabled: false)
  restored.set(2, at: 1, enabled: false)
  restored.set(2, at: 1, enabled: false)
  #expect(restored.count == 7 && restored.marked == 7 && restored.index(at: 1) == 3)
  #expect(restored.export?.count == 7)
  let reset = try await restored.applying(.exclude)
  #expect(reset.count == 0 && reset.choice.count == 0 && reset.export == nil)
  let unfiltered = try await reset.filtered(by: " ", checkedOnly: false)
  let rechecked = try await unfiltered.applying(.include)
  #expect(rechecked.export?.count == 10 && rechecked.marked == 10)
}

#if DEBUG
  private let network = ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil

  @Test(
    .enabled(if: network),
    arguments: [
      "clean", "subset", "reviewed", "between", "late", "resume", "paused", "collision", "local",
      "silent", "stale",
    ])
  func offlineBatchRequiresIndependentProofAtPublication(_ mode: String) async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
    let root = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"]))
    let ready = root.appending(path: "differences-" + mode)
    let log = ready.appendingPathExtension("calls")
    let storage = try batchStorage(mode, port: port)
    let fm = FileManager.default
    let directory = root.appending(path: "Output-" + mode, directoryHint: .isDirectory)
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: directory) }
    let destination = directory.appending(path: "Changes")
    let parent = try await LocalCopyFolder.inspect(directory)
    let approval = CopyApproval(
      destination, in: parent, from: storage, generation: storage.sessionGeneration)
    if mode == "stale" {
      let prior = try await storage.list("")
      try #require(prior.allSatisfy { $0.etag == "\"old\"" } && prior.count == 3)
    }
    let listed = mode == "between"
    let rows = try [
      batchFile("first.txt", from: storage, value: listed ? nil : 102),
      batchFile("last.txt", from: storage, finding: .added),
    ]
    let batch = try #require(try OfflineServerBatch(rows: rows, origin: storage.currentSession))
    var selection = OfflineBatchChoice(batch)
    if mode == "subset" { selection.set(0, enabled: false) }
    let choice = selection
    let stage = FolderCopy.staging(destination).appending(path: "contents/first.txt")
    let sentinel = Data(repeating: 69, count: 17)
    let control = DownloadControl()
    let receive: @Sendable (DownloadControl) async throws -> Void = { signal in
      try await choice.save(from: storage, to: destination, approval: approval, control: signal) {
        done, _ in
        if mode == "resume" && done > 0 && signal !== control { signal.cancel() }
      }
    }
    if mode == "resume" {
      await #expect(throws: CancellationError.self) { try await receive(DownloadControl()) }
      #expect(!fm.fileExists(atPath: destination.path))
      #expect(try Data(contentsOf: stage) == Data(repeating: 102, count: 17))
      try Data().write(to: ready)
    }
    control.observeFolderVerification { signal in
      do {
        switch mode {
        case "paused":
          signal.pause()
          try Data().write(to: ready)
          signal.resume()
        case "collision": try sentinel.write(to: destination, options: .withoutOverwriting)
        case "local":
          let writer = try FileHandle(forWritingTo: stage)
          try writer.write(contentsOf: sentinel)
          try writer.close()
        default: break
        }
      } catch { Issue.record(error) }
    }
    switch mode {
    case "clean", "subset", "stale":
      try await receive(control)
      let first = destination.appending(path: "first.txt")
      if mode != "subset" {
        #expect(try Data(contentsOf: first) == Data(repeating: 102, count: 17))
      } else {
        #expect(!fm.fileExists(atPath: first.path))
      }
      #expect(
        try Data(contentsOf: destination.appending(path: "last.txt"))
          == Data(repeating: 108, count: 17))
      #expect(await storage.statistics().bytes == choice.estimatedBytes)
    case "silent":
      let job = Task { try await receive(control) }
      defer {
        try? Data().write(to: ready)
        job.cancel()
      }
      let waiting = ready.appendingPathExtension("started")
      for _ in 0..<200 where !fm.fileExists(atPath: waiting.path) {
        try await Task.sleep(for: .milliseconds(10))
      }
      try #require(fm.fileExists(atPath: waiting.path))
      let start = ContinuousClock.now
      control.cancel()
      await #expect(throws: CancellationError.self) { try await job.value }
      #expect(start.duration(to: .now) < .seconds(2))
      #expect(!fm.fileExists(atPath: FolderCopy.staging(destination).path))
      #expect(!fm.fileExists(atPath: destination.path))
    default:
      do {
        try await receive(control)
        Issue.record("Published conflicting batch \(mode)")
      } catch let failure as Failure {
        #expect(failure.status == 412)
        if mode == "local" || mode == "collision" {
          #expect(!failure.message.contains(OfflineServerCopy.changed.message))
        } else {
          let affected = mode == "late" ? "last.txt" : "first.txt"
          #expect(failure.message == OfflineServerCopy.changed(at: affected).message)
        }
      }
      if mode == "collision" {
        #expect(try Data(contentsOf: destination) == sentinel)
      } else {
        #expect(!fm.fileExists(atPath: destination.path))
      }
      if mode == "local" { #expect(try Data(contentsOf: stage) == sentinel) }
    }
    let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    #expect(!calls.contains("unselected.txt"))
    if mode == "clean" { #expect(calls == ["LIST", "first.txt", "last.txt", "last.txt", "LIST"]) }
    if mode == "stale" {
      #expect(calls == ["LIST", "LIST", "first.txt", "last.txt", "last.txt", "LIST"])
    }
    if mode == "subset" { #expect(calls == ["LIST", "last.txt", "last.txt", "LIST"]) }
    if mode == "reviewed" { #expect(calls == ["LIST", "first.txt"]) }
    if mode == "between" || mode == "paused" || mode == "resume" {
      #expect(calls.filter { $0 == "first.txt" }.count == 2)
    }
    if mode == "late" { #expect(calls.last == "LIST" && calls.count == 5) }
    print("BATCH_PROOF", mode, calls)
  }
#endif

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_OFFLINE_SCALE"] == "1"))
func offlineBatchLargeSelection() async throws {
  let count = 100_000
  let storage = try batchStorage("scale")
  let rows = try (0..<count).map { try batchFile("Item\($0).txt", from: storage) }
  let entries = rows.compactMap(\.serverCopy?.entry)
  let all = try #require(try OfflineServerBatch(rows: rows, origin: storage.currentSession))
  let destination = URL.temporaryDirectory.appending(path: "New folder")
  let picker = OfflineBatchPicker(OfflineBatchChoice(all))
  for term in ["Item99999.", "Item1", ".txt"] {
    let before = try ProcessSample()
    let start = ContinuousClock.now
    let filtered = try await picker.filtered(by: term, checkedOnly: false)
    let found = ContinuousClock.now
    let choice = try await filtered.applying(.only)
    let applied = ContinuousClock.now
    let after = try ProcessSample()
    let expected = term == ".txt" ? count : term == "Item1" ? 11111 : 1
    #expect(filtered.count == expected && choice.export?.count == expected)
    #expect(choice.choice.size == 17 * Int64(expected))
    print(
      "OFFLINE_FILTER", term, expected, "find", start.duration(to: found), "only",
      found.duration(to: applied), "footprint_delta", Int64(after.memory) - Int64(before.memory))
  }
  for everything in [false, true] {
    let before = try ProcessSample()
    let start = ContinuousClock.now
    var selection = OfflineBatchChoice(all)
    if !everything {
      selection.selectAll(false)
      selection.set(count - 1, enabled: true)
    }
    for index in 0..<1000 {
      let selected = selection.includes(index)
      selection.set(index, enabled: !selected)
      selection.set(index, enabled: selected)
    }
    let chose = ContinuousClock.now
    let batch = try selection.selected()
    let plan = try batch.manifest(storage, to: destination)
    let built = ContinuousClock.now
    try plan.check(entries, in: "")
    let end = ContinuousClock.now
    let after = try ProcessSample()
    let expected = everything ? count : 1
    #expect(plan.plan.files.count == expected && batch.estimatedBytes == 34 * Int64(expected))
    #expect(plan.plan.files.last?.relative == entries.last?.name)
    print(
      "OFFLINE_BATCH", expected, "toggle", start.duration(to: chose), "build",
      chose.duration(to: built), "check", built.duration(to: end), "footprint_delta",
      Int64(after.memory) - Int64(before.memory))
  }
}

@Test func offlineBatchKeepsExactCaseFoldingForDestinationNames() {
  let ascii = String(decoding: Array(UInt8(0)...127), as: UTF8.self)
  let names =
    [
      ascii, "", "I", "Item_0921.TXT", "İ", "ı", "Σςσ", "K", "Ａ", "ß", "ẞ", "ﬁ", "café",
      "cafe\u{301}", "💾",
    ]
    + (0...127).map { "Path-File\(Unicode.Scalar($0)!)-Tail" }
  for name in names {
    let original = name.folding(options: .caseInsensitive, locale: nil)
      .precomposedStringWithCanonicalMapping
    #expect(TransferPreview.folded(name).utf8.elementsEqual(original.utf8))
  }
}

#if DEBUG
  /// Saving one server version must not evict Finder's other folders.
  /// Hold real LIST responses at both ends of the download to make
  /// cancellation and pause races deterministic.
  @Test(
    .enabled(if: network),
    arguments: [
      "plain", "compared", "stale", "splice", "late", "alias", "first", "final", "pause", "resume",
      "quick", "reuse", "blink",
    ])
  func offlineSingleExport(_ scenario: String) async throws {
    try await downloadAgainstHeldListing(scenario, kind: .offline)
  }

  @Test(
    .enabled(if: network),
    arguments: ["first", "final", "pause", "resume", "quick", "reuse", "blink"])
  func managedDownloadListing(_ scenario: String) async throws {
    try await downloadAgainstHeldListing(scenario, kind: .file)
  }


  /// The unpaused branch may finish while the second branch still holds
  /// an unread companion stream. A pause after local verification has
  /// the same effect. Neither may reuse that response as current evidence.
  @Test(.enabled(if: network), arguments: ["before", "after"])
  func pausedPairWithReusedVersion(_ point: String) async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
    let root = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"]))
    let mode = "pair-" + point
    let storage = try batchStorage(mode, port: port)
    let dir = root.appending(path: "Local-" + mode, directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let first = CopyDestination(dir.appending(path: "first"))
    let other = CopyDestination(dir.appending(path: "other"))
    if point == "after" { other.control.suspendAfterVerificationForTesting() }
    let entry = try await storage.stat("first.txt")
    let job = Task {
      try await storage.downloadPair("first.txt", entry: entry, first: first, second: other) {
        index, progress, _ in
        if index == 1 && progress == 0 && point == "before" { other.control.pause() }
      }
    }
    defer {
      other.control.cancel()
      first.control.cancel()
      job.cancel()
    }
    let stop = ContinuousClock.now.advanced(by: .seconds(8))
    while other.control.parkedCount == 0 || !fm.fileExists(atPath: first.url.path) {
      try #require(ContinuousClock.now < stop)
      try await Task.sleep(for: .milliseconds(10))
    }
    let original = Data(repeating: 102, count: 17)
    try #require(try Data(contentsOf: first.url) == original)
    try #require(!fm.fileExists(atPath: other.url.path))
    try Data().write(to: root.appending(path: "differences-" + mode), options: .withoutOverwriting)
    other.control.resume()
    let result = try await job.value
    #expect(result[0] == .saved)
    if case .failed = result[1] {} else { Issue.record("Published a stale paired response") }
    #expect(!fm.fileExists(atPath: other.url.path))
    #expect(try Data(contentsOf: first.url) == original)
    let calls = try String(
      contentsOf: root.appending(path: "differences-" + mode + ".calls"), encoding: .utf8)
    #expect(calls.split(separator: "\n").filter { $0 == "first.txt" }.count >= 2)
  }

  private enum CopyKind: String {
    case file, folder
    case offline = "one"
  }

  @Test(
    .enabled(if: network),
    arguments: ["first", "final", "pause", "resume", "quick", "reuse", "blink"])
  func managedFolderListing(_ scenario: String) async throws {
    try await downloadAgainstHeldListing(scenario, kind: .folder)
  }

  /// With the first LIST already in flight, each other download must
  /// be removable without releasing the owner of the volume queue.
  private func withdrawQueuedDownloads(
    on storage: Storage, in directory: URL, parent: LocalCopyFolder, log: URL
  ) async throws {
    let signals = (0..<8).map { _ in DownloadControl() }
    let completed = Mutex(0)
    let blocked = signals.enumerated().map { i, stop in
      Task {
        defer { completed.withLock { $0 += 1 } }
        let target = directory.appending(path: "Pending-\(i).txt")
        let approval = CopyApproval(
          target, in: parent, from: storage, generation: storage.sessionGeneration)
        try await storage.download(
          "last.txt", to: target, control: stop, verifiedCopy: true, approval: approval
        ) { _, _ in }
      }
    }
    defer {
      for signal in signals { signal.cancel() }
      for task in blocked { task.cancel() }
    }
    for _ in 0..<500 where signals.contains(where: { $0.monitoredReadCount == 0 }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(signals.allSatisfy { $0.monitoredReadCount == 1 })
    let start = ContinuousClock.now
    for signal in signals { signal.cancel() }
    for _ in 0..<400 where completed.withLock({ $0 }) != signals.count {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(completed.withLock { $0 } == signals.count)
    for task in blocked { await #expect(throws: CancellationError.self) { try await task.value } }
    #expect(signals.allSatisfy { $0.monitoredReadCount == 0 })
    #expect(try String(contentsOf: log, encoding: .utf8) == "LIST\n")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    print("SINGLE_QUEUED", signals.count, start.duration(to: .now))
  }

  private func downloadAgainstHeldListing(_ scenario: String, kind: CopyKind) async throws {
    let offline = kind == .offline
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
    let root = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"]))
    let mode = kind.rawValue + "-" + scenario
    let barrier = root.appending(path: "differences-" + mode)
    let log = barrier.appendingPathExtension("calls")
    let storage = try batchStorage(mode, port: port)
    let manager = FileManager.default
    let directory = root.appending(path: "Local-" + mode, directoryHint: .isDirectory)
    try manager.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: directory) }
    let target = directory.appending(path: kind == .folder ? "Folder" : "Saved.txt")
    let parent = try await LocalCopyFolder.inspect(directory)
    let approval = CopyApproval(
      target, in: parent, from: storage, generation: storage.sessionGeneration)
    let compare = !["plain", "splice", "first"].contains(scenario)
    let row = try batchFile("first.txt", from: storage, value: compare ? 102 : nil)
    let file = try #require(row.serverCopy)
    let control = DownloadControl()
    let warm = ["plain", "compared", "stale"].contains(scenario)
    if warm {
      let siblings = try await storage.list("Neighbors")
      try #require(siblings.map(\.name) == ["sibling.txt"])
    }
    let finished = Mutex(false)
    let job = Task {
      defer { finished.withLock { $0 = true } }
      if kind == .folder {
        try await storage.downloadFolder(
          "", to: target, control: control, selection: [file.path: false], approval: approval
        ) { _, _ in }
      } else if offline {
        try await file.save(from: storage, to: target, approval: approval, control: control) {
          _, _ in
        }
      } else {
        try await storage.download(
          file.path, to: target, control: control, verifiedCopy: true, approval: approval
        ) { _, _ in }
      }
    }
    defer {
      try? Data().write(to: barrier, options: .withoutOverwriting)
      job.cancel()
      control.cancel()
    }
    let hold = ["first", "final", "pause", "resume", "quick", "reuse", "blink"].contains(scenario)
    if hold {
      let started = barrier.appendingPathExtension("started")
      for _ in 0..<600 where !manager.fileExists(atPath: started.path) {
        if finished.withLock({ $0 }) { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      if !manager.fileExists(atPath: started.path), finished.withLock({ $0 }) {
        try await job.value  // Report the underlying transport failure.
        throw Failure("Export completed before the server held its listing")
      }
      try #require(manager.fileExists(atPath: started.path))
      if kind == .file && scenario == "first" {
        try await withdrawQueuedDownloads(on: storage, in: directory, parent: parent, log: log)
        #expect(!finished.withLock { $0 } && control.monitoredReadCount == 1)
      }
      if scenario == "quick" || scenario == "blink" {
        control.pause()
        control.resume()
        try Data().write(to: barrier, options: .withoutOverwriting)
      } else {
        let before = ContinuousClock.now
        let pause = ["pause", "resume", "reuse"].contains(scenario)
        if pause { control.pause() } else { control.cancel() }
        while !finished.withLock({ $0 }) && control.parkedCount == 0
          && before.duration(to: .now) < .seconds(2)
        {
          try await Task.sleep(for: .milliseconds(5))
        }
        print("SINGLE_WAIT", mode, before.duration(to: .now))
        #expect(!manager.fileExists(atPath: target.path))
        #expect(pause ? control.parkedCount == 1 : finished.withLock({ $0 }))
        if !offline {
          // Do real unrelated I/O while the original request is still held.
          let resumed = ContinuousClock.now
          let sibling = try await storage.stat("last.txt", browsing: true)
          let content = try await storage.read(
            "last.txt", entry: sibling, at: 0, count: 17, browsing: true)
          #expect(content == Data(repeating: 108, count: 17))
          #expect(resumed.duration(to: .now) < .seconds(2))
          print("SINGLE_FREE", mode, resumed.duration(to: .now))
        }
        try Data().write(to: barrier, options: .withoutOverwriting)
        if pause { control.resume() }
      }
    }
    switch scenario {
    case "first", "final": await #expect(throws: CancellationError.self) { try await job.value }
    case "splice", "late", "resume", "quick":
      await #expect(throws: Failure.self) { try await job.value }
    case "alias", "reuse", "blink":
      let issue = await #expect(throws: Failure.self) { try await job.value }
      #expect(issue?.status == 412)
    default:
      try await job.value
      let saved = kind == .folder ? target.appending(path: file.path) : target
      if kind == .folder {
        #expect(try manager.contentsOfDirectory(atPath: target.path) == [file.path])
      }
      #expect(try Data(contentsOf: saved) == Data(repeating: 102, count: 17))
      let reads: Int64 = scenario == "pause" ? 2 : 1
      #expect(await storage.statistics().bytes == reads * file.estimatedBytes + (offline ? 0 : 17))
    }
    if !warm && scenario != "pause" { #expect(!manager.fileExists(atPath: target.path)) }
    if warm {
      let siblings = try await storage.list("Neighbors")
      #expect(siblings.map(\.name) == ["sibling.txt"])
    }
    let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    print("SINGLE_PROOF", mode, calls)
    if warm {
      #expect(calls.filter { $0 == "NEIGHBORS" }.count == 1)
      #expect(calls.filter { $0 == "first.txt" }.count == (compare ? 1 : 2))
    }
    if scenario == "alias" || scenario == "first" { #expect(!calls.contains("first.txt")) }
    // Count only actual transfers, including the proof for a completed
    // file from before the pause. An unchanged ETag is not that proof.
    let reads = calls.filter { $0 == "first.txt" }.count
    switch scenario {
    case "pause":
      #expect(reads == 2)
      #expect(calls.suffix(2) == ["first.txt", "LIST"])
    case "reuse", "blink":
      #expect(reads == 2)
      #expect(calls.last == "first.txt")
    case "resume":
      #expect(reads == (kind == .folder ? 2 : 1))
      #expect(calls.last == "LIST")
    case "quick":
      #expect(reads == 1)
      #expect(calls.suffix(2) == ["LIST", "LIST"])
    default: break
    }
    if !offline && ["pause", "resume", "reuse"].contains(scenario) {
      let sibling = try #require(calls.firstIndex(of: "last.txt"))
      #expect(calls[sibling...].contains(scenario == "resume" ? "LIST" : "first.txt"))
    }
  }
#endif

#if DEBUG
  @Test(.enabled(if: network), arguments: ["stable", "renamed", "cancel", "quick", "reset"])
  func managedFolderRestart(_ event: String) async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
    let base = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"]))
    let storage = try batchStorage("tree-" + event, port: port)
    let dir = base.appending(path: "Results-" + event, directoryHint: .isDirectory)
    let gate = base.appending(path: "differences-tree-" + event)
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let output = dir.appending(path: "Project")
    let approved = CopyApproval(
      output, in: try await LocalCopyFolder.inspect(dir), from: storage,
      generation: storage.sessionGeneration)
    let control = DownloadControl()
    let done = Mutex(false)
    let job = Task {
      defer { done.withLock { $0 = true } }
      try await storage.downloadFolder("Docs", to: output, control: control, approval: approved) {
        _, _ in
      }
    }
    defer {
      try? Data().write(to: gate, options: .withoutOverwriting)
      control.cancel()
      job.cancel()
    }
    let started = gate.appendingPathExtension("started")
    for _ in 0..<600 where !fm.fileExists(atPath: started.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(fm.fileExists(atPath: started.path))
    let quitting = event == "cancel" || event == "reset"
    switch event {
    case "cancel": control.cancel()
    case "reset": storage.resetSession()
    case "quick":
      control.pause()
      control.resume()
    default: control.pause()
    }
    if event != "quick" {
      let start = ContinuousClock.now
      while !done.withLock({ $0 }) && control.parkedCount == 0
        && start.duration(to: .now) < .seconds(2)
      {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(quitting ? done.withLock({ $0 }) : control.parkedCount == 1)
      #expect(try fm.contentsOfDirectory(atPath: dir.path).isEmpty)
    }
    try Data().write(to: gate, options: .withoutOverwriting)
    if !quitting && event != "quick" { control.resume() }
    if event == "cancel" {
      await #expect(throws: CancellationError.self) { try await job.value }
    } else if event == "reset" || event == "renamed" {
      await #expect(throws: Failure.self) { try await job.value }
    } else {
      try await job.value
      #expect(try fm.contentsOfDirectory(atPath: output.path) == ["first.txt"])
      #expect(
        try Data(contentsOf: output.appending(path: "first.txt")) == Data(repeating: 102, count: 17)
      )
    }
    let calls = try String(contentsOf: gate.appendingPathExtension("calls"), encoding: .utf8).split(
      separator: "\n"
    ).map(String.init)
    #expect(calls.prefix(2) == ["LIST", "CHILD"])
    #expect(!calls.contains("Docs/old.txt"))
    if quitting || event == "renamed" {
      #expect(try fm.contentsOfDirectory(atPath: dir.path).isEmpty)
      #expect(calls == (quitting ? ["LIST", "CHILD"] : ["LIST", "CHILD", "LIST"]))
    } else {
      #expect(calls == ["LIST", "CHILD", "LIST", "CHILD", "Docs/first.txt", "LIST", "CHILD"])
    }
    print("FOLDER_RESTART", event, calls)
  }
#endif

#if DEBUG
  @Test(.enabled(if: network))
  func heldOfflineVersionListing() async throws {
    for scenario in ["parallel", "cancel", "busy", "limited", "reset"] {
      try await checkHeldOfflineVersion(scenario)
    }
  }

  private func checkHeldOfflineVersion(_ scenario: String) async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(
      (env["MOUNTLY_AUXILIARY_TEST_PORT"] ?? env["MOUNTLY_INTERRUPTED_PORT"]).flatMap(Int.init))
    let base = URL(filePath: try #require(env["MOUNTLY_READER_BARRIER"]))
    let name = "versions-" + scenario
    let marker = base.appending(path: "differences-" + name)
    let ready = marker.appendingPathExtension("started")
    let storage = try batchStorage(name, port: port, limited: scenario == "limited")
    let held = scenario == "busy" ? AuxiliaryRead(storage.profile) : nil
    if scenario == "busy" { try #require(held != nil) }
    defer { withExtendedLifetime(held) {} }
    let session = storage.currentSession
    let original = Entry(name: "first.txt", size: 17, etag: "\"v1\"")
    let done = Mutex(false)
    let review = Task {
      defer { done.withLock { $0 = true } }
      let reader = storage.offlineReader(session: session.generation)
      #expect((reader.lane == nil) == (scenario == "limited" || scenario == "busy"))
      return try await OfflineVersionReport.run(
        originals: [original.name: original], receipts: [:], selection: [original.name],
        kind: .dav, origin: session,
        list: { try await reader.list($0) })
    }
    defer {
      review.cancel()
      try? Data().write(to: marker, options: .withoutOverwriting)
    }
    let fm = FileManager.default
    for _ in 0..<600 where !fm.fileExists(atPath: ready.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(fm.fileExists(atPath: ready.path))
    let start = ContinuousClock.now
    switch scenario {
    case "reset": storage.resetSession()
    case "parallel": break
    default: review.cancel()
    }
    let responded = Mutex(false)
    let finder = Task {
      defer { responded.withLock { $0 = true } }
      return try await storage.finderList("")
    }
    defer { finder.cancel() }
    let timeLimit = start.advanced(by: .seconds(2))
    while (!responded.withLock({ $0 }) || (scenario != "parallel" && !done.withLock({ $0 })))
      && ContinuousClock.now < timeLimit
    {
      try await Task.sleep(for: .milliseconds(5))
    }
    let elapsed = start.duration(to: .now)
    #expect(responded.withLock { $0 })
    #expect(done.withLock { $0 } == (scenario != "parallel"))
    try Data().write(to: marker, options: .withoutOverwriting)
    let fresh = try await finder.value
    #expect(fresh.count == 3 && fresh.allSatisfy { $0.etag == "\"v1\"" })
    switch scenario {
    case "parallel":
      let report = try await review.value
      #expect(report.counts[.changed] == 1)
    case "reset":
      await #expect(throws: Failure.self) { _ = try await review.value }
    default:
      await #expect(throws: CancellationError.self) { _ = try await review.value }
    }
    let repeated = try await storage.finderList("")
    #expect(repeated.count == 3 && repeated.allSatisfy { $0.etag == "\"v1\"" })
    let calls = try String(contentsOf: marker.appendingPathExtension("calls"), encoding: .utf8)
    #expect(calls == "LIST\nLIST\n")
    print("HELD_VERSIONS", scenario, elapsed)
  }
#endif
