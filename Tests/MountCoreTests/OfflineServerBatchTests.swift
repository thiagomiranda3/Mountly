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

private func batchStorage(_ mode: String, port: Int = 1) throws -> Storage {
  var p = Profile()
  p.name = "Differences"
  p.kind = .dav
  p.host = "127.0.0.1"
  p.port = port
  p.root = "differences-" + mode
  p.allowPlain = true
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
func offlineBatchLargeSelection() throws {
  let count = 100_000
  let storage = try batchStorage("scale")
  let rows = try (0..<count).map { try batchFile("Item\($0).txt", from: storage) }
  let entries = rows.compactMap(\.serverCopy?.entry)
  let all = try #require(try OfflineServerBatch(rows: rows, origin: storage.currentSession))
  let destination = URL.temporaryDirectory.appending(path: "New folder")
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
