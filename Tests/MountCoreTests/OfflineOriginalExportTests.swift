import Foundation
import Synchronization
import Testing

@testable import MountCore

private struct OriginalExportLab: Sendable {
  let fixture: OfflineAuditFixture
  let storage: Storage
  let output = URL.temporaryDirectory.appending(path: UUID().uuidString)
  var destination: URL { output.appending(path: "Originals") }
  var partial: URL { FolderCopy.staging(destination).appending(path: "contents") }

  init() throws {
    var profile = Profile()
    profile.kind = .dav
    profile.host = "127.0.0.1"
    profile.port = 1
    profile.name = "Local original export"
    storage = try Storage(Account(profile))
    fixture = try OfflineAuditFixture()
    do {
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    } catch {
      fixture.remove()
      throw error
    }
  }

  func clean() {
    fixture.remove()
    try? FileManager.default.removeItem(at: output)
  }

  var inventory: OfflineInventory {
    let base = fixture.inventory
    let empty = Entry(name: "Vazia", directory: true)
    var items = base.originals
    items["Projetos/Vazia"] = empty
    let list = base.directories?.first?.items ?? []
    return .init(
      originals: items,
      directories: [
        .init(path: "Projetos", items: list + [empty], bytes: 0),
        .init(path: "Projetos/Vazia", items: [], bytes: 0),
      ], revisions: base.revisions, archive: base.archive)
  }

  func batch(_ selection: Set<String>? = nil) throws -> OfflineOriginalExport {
    let source = inventory
    return try OfflineOriginalExport(
      inventory: source, source: "test-disk", selection: selection,
      approved: source.estimate(selection: selection))
  }

  func save(
    _ batch: OfflineOriginalExport, control: DownloadControl = DownloadControl(),
    validate: @escaping @Sendable () async throws -> Void = {},
    progress: @escaping OfflineOriginalExport.Progress = { _, _ in }
  ) async throws {
    let folder = try await LocalCopyFolder.inspect(output)
    let approval = CopyApproval(
      destination, in: folder, from: storage, generation: storage.sessionGeneration)
    try await batch.save(
      from: storage, to: destination, approval: approval, control: control, validate: validate,
      progress: progress)
  }
}

@Test func offlineOriginalExportPreservesHierarchyAndIgnoresDrafts() async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let f = lab.fixture
  let selected = try lab.batch(["Projetos", f.big.decomposedStringWithCanonicalMapping])
  let draft = f.folder.appending(path: "Draft")
  try Data("An unrelated edit".utf8).write(to: draft)
  try f.changeByte(f.other)
  let samples = Mutex([(Int64, Int64)]())
  try await lab.save(selected, progress: { n, size in samples.withLock { $0.append((n, size)) } })
  let numbers = samples.withLock { $0 }
  #expect(numbers.count == 6)
  #expect(numbers.first?.0 == 0 && numbers.last?.0 == Int64(f.first.count))
  #expect(numbers.map(\.0) == numbers.map(\.0).sorted())
  #expect(numbers.allSatisfy { $0.1 == Int64(f.first.count) })
  #expect(try CheckedDirectory(lab.destination).verified() == ["Projetos"])
  let names = try CheckedDirectory(lab.destination.appending(path: "Projetos")).verified()
  #expect(Set(names) == ["Vazia", "empty", "Café"])
  #expect(
    try CheckedDirectory(lab.destination.appending(path: "Projetos/Vazia")).verified().isEmpty)
  #expect(try Data(contentsOf: lab.destination.appending(path: f.big)) == f.first)
  #expect(try Data(contentsOf: lab.destination.appending(path: "Projetos/empty")).isEmpty)
  #expect(try Data(contentsOf: draft) == Data("An unrelated edit".utf8))
  #expect(try CheckedDirectory(lab.output).verified() == ["Originals"])
  await #expect(throws: Failure.self) { try await lab.save(selected) }
  #expect(try Data(contentsOf: lab.destination.appending(path: f.big)) == f.first)
}

@Test func offlineOriginalExportCancelsAndResumesVerifiedFiles() async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let job = try lab.batch()
  let control = DownloadControl()
  let first = Int64(lab.fixture.second.count)
  await #expect(throws: CancellationError.self) {
    try await lab.save(
      job, control: control, progress: { n, _ in if n > first { control.cancel() } })
  }
  #expect(!FileManager.default.fileExists(atPath: lab.destination.path))
  let stage = lab.partial.appending(path: lab.fixture.small)
  let previous = try #require(try FolderCopy.info(stage))
  #expect(try Data(contentsOf: stage) == lab.fixture.second)
  #expect(try CheckedDirectory(lab.partial.appending(path: "Projetos")).verified() == ["Vazia"])
  try await lab.save(job)
  let finished = lab.destination.appending(path: lab.fixture.small)
  #expect(try FolderCopy.info(finished).map(CopyNode.init) == CopyNode(previous))
  #expect(try Data(contentsOf: finished) == lab.fixture.second)
  #expect(
    try Data(contentsOf: lab.destination.appending(path: lab.fixture.big)) == lab.fixture.first)
}

private enum ExportFault: CaseIterable, Sendable {
  case original, blocks, missing, stagedFile, unexpected, receipt, otherScope, differentDisk
}

@Test(arguments: ExportFault.allCases)
private func offlineOriginalExportRejectsUnsafeResume(_ fault: ExportFault) async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let fixture = lab.fixture
  let job = try lab.batch()
  let control = DownloadControl()
  await #expect(throws: CancellationError.self) {
    try await lab.save(
      job, control: control,
      progress: { bytes, total in
        if bytes == total { control.cancel() }
      })
  }
  let existing = lab.partial.appending(path: fixture.big)
  let extra = lab.partial.appending(path: "User file")
  #expect(try Data(contentsOf: existing) == fixture.first)
  var retry = job
  switch fault {
  case .original: try fixture.changeByte(fixture.original)
  case .blocks: try fixture.changeByte(fixture.table, at: 33)
  case .missing: try FileManager.default.removeItem(at: fixture.other)
  case .stagedFile: try fixture.changeByte(existing)
  case .unexpected: try Data("preserved".utf8).write(to: extra)
  case .receipt:
    try fixture.changeByte(FolderCopy.staging(lab.destination).appending(path: "progress"), at: 64)
  case .otherScope: retry = try lab.batch(["Projetos"])
  case .differentDisk:
    retry = OfflineOriginalExport(
      inventory: job.inventory, source: "other", selection: nil, approved: job.approved)
  }
  let prior = try Data(contentsOf: existing)
  await #expect(throws: Failure.self) { try await lab.save(retry) }
  #expect(!FileManager.default.fileExists(atPath: lab.destination.path))
  #expect(try Data(contentsOf: existing) == prior)
  if case .unexpected = fault { #expect(try Data(contentsOf: extra) == Data("preserved".utf8)) }
}

private enum PublicationFault: CaseIterable, Sendable {
  case destination, changedFolder, anotherSession, changedFile, cancellation, newReceipt
}

@Test(arguments: PublicationFault.allCases)
private func offlineOriginalExportRejectsLastMomentChanges(_ fault: PublicationFault) async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let job = try lab.batch()
  let pass = Mutex(0)
  let control = DownloadControl()
  let other = Data("An external file".utf8)
  let moved = lab.output.deletingLastPathComponent().appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: moved) }
  let validate: @Sendable () async throws -> Void = {
    let current = pass.withLock {
      $0 += 1
      return $0
    }
    guard current == 2 else { return }
    switch fault {
    case .destination: try other.write(to: lab.destination, options: .withoutOverwriting)
    case .changedFolder:
      try FileManager.default.moveItem(at: lab.output, to: moved)
      try FileManager.default.createDirectory(at: lab.output, withIntermediateDirectories: false)
    case .anotherSession: lab.storage.resetSession()
    case .changedFile: try lab.fixture.changeByte(lab.partial.appending(path: lab.fixture.big))
    case .cancellation: control.cancel()
    case .newReceipt: throw Failure("Session was modified")
    }
  }
  if case .cancellation = fault {
    await #expect(throws: CancellationError.self) {
      try await lab.save(job, control: control, validate: validate)
    }
  } else {
    await #expect(throws: Failure.self) {
      try await lab.save(job, control: control, validate: validate)
    }
  }
  #expect(pass.withLock { $0 } == 2)
  if case .destination = fault {
    #expect(try Data(contentsOf: lab.destination) == other)
  } else {
    #expect(!FileManager.default.fileExists(atPath: lab.destination.path))
  }
  #expect(try Data(contentsOf: lab.fixture.original) == lab.fixture.first)
}

@Test func offlineOriginalExportPausesAndRechecksSourceBeforeContinuing() async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let job = try lab.batch()
  let control = DownloadControl()
  let first = Mutex(true)
  let passes = Mutex(0)
  try await lab.save(
    job, control: control, validate: { passes.withLock { $0 += 1 } },
    progress: { value, total in
      if value > 0 && value < total
        && first.withLock({ flag in
          let initial = flag
          flag = false
          return initial
        })
      {
        control.pause()
        control.resume()
      }
    })
  #expect(passes.withLock { $0 } == 3)
  #expect(
    try Data(contentsOf: lab.destination.appending(path: lab.fixture.big)) == lab.fixture.first)
}

@Test func offlineOriginalExportRejectsInternalDestinationThroughLink() async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let nested = lab.fixture.folder.appending(path: "Private")
  try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
  let alias = lab.output.appending(path: "Link")
  try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nested)
  let job = try lab.batch()
  for path in [lab.fixture.folder, nested, alias] {
    let folder = try await LocalCopyFolder.inspect(path)
    let dest = path.appending(path: "Do not save here")
    let approval = CopyApproval(
      dest, in: folder, from: lab.storage, generation: lab.storage.sessionGeneration)
    await #expect(throws: Failure.self) {
      try await job.save(
        from: lab.storage, to: dest, approval: approval, control: DownloadControl(), validate: {},
        progress: { _, _ in })
    }
    #expect(!FileManager.default.fileExists(atPath: dest.path))
    #expect(!FileManager.default.fileExists(atPath: FolderCopy.staging(dest).path))
  }
  #expect(try CheckedDirectory(nested).verified().isEmpty)
}

@Test func offlineOriginalExportEmptyItemsAndExactSpelling() async throws {
  for selection: Set<String> in [["Projetos/empty", "Projetos/Vazia"], ["Projetos/Cafe\u{301}"]] {
    let lab = try OriginalExportLab()
    defer { lab.clean() }
    let job = try lab.batch(selection)
    let plan = try job.inventory.originalPlan(
      for: selection, approved: job.approved, source: job.source, destination: lab.destination)
    try await lab.save(job)
    if selection.count == 2 {
      #expect(plan.files.count == 1 && plan.bytes == 0 && plan.directories.count == 3)
      #expect(try Data(contentsOf: lab.destination.appending(path: "Projetos/empty")).isEmpty)
      #expect(
        try CheckedDirectory(lab.destination.appending(path: "Projetos/Vazia")).verified().isEmpty)
    } else {
      #expect(plan.files.first?.relative.utf8.elementsEqual(lab.fixture.big.utf8) == true)
      #expect(
        try Data(contentsOf: lab.destination.appending(path: lab.fixture.big)) == lab.fixture.first)
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: lab.destination.appending(path: lab.fixture.small).path))
  }
}

@Test func offlineOriginalPlanRejectsAliasesAndUnsafeComponents() throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let inventory = lab.inventory
  let approved = try inventory.estimate(selection: nil)
  let baseline = try inventory.originalPlan(
    for: nil, approved: approved, source: "lab", destination: lab.destination)
  let overlap = try inventory.originalPlan(
    for: ["Projetos", lab.fixture.big, lab.fixture.small], approved: approved, source: "lab",
    destination: lab.destination)
  #expect(baseline.identity == overlap.identity)
  let paths = [
    "ATAS", "projetos", "Projetos/CAFÉ", "Ghost/child", "../outside", "Projetos//empty", "/top",
    "NUL\0name", "bad\nline", String(repeating: "a", count: 256),
  ]
  for extra in paths {
    var files = inventory.originals
    files[extra] = Entry(name: extra.remoteName ?? extra, size: 0)
    let malformed = OfflineInventory(
      originals: files, directories: inventory.directories, revisions: [:],
      archive: inventory.archive)
    #expect(throws: Failure.self) {
      try malformed.originalPlan(
        for: nil, approved: approved, source: "lab", destination: lab.destination)
    }
  }
}

/// Synchronize on the actual pause and on admission of a second operation
/// for this profile. Time spent queued behind other tests is not a failure.
func withPausedOriginal(
  profile: UUID,
  operation:
    @escaping @Sendable (DownloadControl, @escaping @Sendable () -> Void) async throws -> Void,
  check: (DownloadControl, Task<Void, any Error>) async throws -> Void
) async throws {
  let control = DownloadControl()
  let (pauses, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  let job = Task {
    defer { signal.finish() }
    try await operation(control) {
      control.pause()
      signal.yield()
    }
  }
  do {
    var iterator = pauses.makeAsyncIterator()
    guard await iterator.next() != nil else {
      try Task.checkCancellation()
      try await job.value
      Issue.record("Export finished before its pause")
      return
    }
    let available = try await RecoveryIO.perform(for: profile) {
      try control.checkCancelled()
      return control.suspended
    }
    try #require(available)
    try await check(control, job)
  } catch {
    control.cancel()
    job.cancel()
    _ = await job.result
    throw error
  }
}

@Test(.timeLimit(.minutes(1)))
func offlineOriginalExportPauseFreesItsSlotDuringFinalReview() async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let job = try lab.batch()
  let pass = Mutex(0)
  try await withPausedOriginal(profile: lab.storage.profile.id) { control, pause in
    try await lab.save(
      job, control: control,
      validate: {
        let step = pass.withLock {
          $0 += 1
          return $0
        }
        if step == 2 { pause() }
      })
  } check: { control, task in
    #expect(!FileManager.default.fileExists(atPath: lab.destination.path))
    control.resume()
    try await task.value
  }
  #expect(pass.withLock { $0 } == 4)
  #expect(
    try Data(contentsOf: lab.destination.appending(path: lab.fixture.big)) == lab.fixture.first)
}

@Test func offlineOriginalExportSupportsAnEmptyDisk() async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let empty = OfflineInventory(
    originals: [:], directories: [], revisions: [:], archive: lab.fixture.folder)
  let plan = try empty.estimate(selection: nil)
  let job = OfflineOriginalExport(inventory: empty, source: "Empty", selection: nil, approved: plan)
  try await lab.save(job)
  #expect(try CheckedDirectory(lab.destination).verified().isEmpty)
}

@Test func offlineOriginalExportReportsTheDamagedPathWithoutPublishing() async throws {
  let lab = try OriginalExportLab()
  defer { lab.clean() }
  let job = try lab.batch()
  try lab.fixture.changeByte(lab.fixture.table)
  let failure = await #expect(throws: Failure.self) { try await lab.save(job) }
  #expect(failure?.message.hasSuffix(lab.fixture.big) == true)
  #expect(!FileManager.default.fileExists(atPath: lab.destination.path))
}

#if DEBUG
  @Test(arguments: [1, 2, 3])
  private func offlineOriginalExportStopsBeforePublishingUnsyncedGroup(_ failAt: Int) async throws {
    let lab = try OriginalExportLab()
    defer { lab.clean() }
    let directory = open(lab.output.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
    try #require(directory >= 0)
    defer { close(directory) }
    guard OriginalDurability.localAPFS(directory) else { return }
    // Zero bytes must still count, including the short final group.
    let entries = (0..<65).map { Entry(name: "original-\($0)", size: 0) }
    let inventory = OfflineInventory(
      originals: Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) }),
      directories: nil, revisions: [:], archive: lab.fixture.folder)
    let job = try OfflineOriginalExport(
      inventory: inventory, source: "batch", selection: nil,
      approved: inventory.estimate(selection: nil))
    let counts = Mutex<[Int]>([])
    do {
      let fail: @Sendable (Int) throws -> Void = { number in
        try counts.withLock {
          $0.append(number)
          if $0.count == failAt { throw POSIXError(.EIO) }
        }
      }
      try await OriginalDurability.$beforeSync.withValue(fail) {
        try await lab.save(job)
      }
      Issue.record("Accepted a failed device synchronization")
      return
    } catch let error as POSIXError {
      #expect(error.code == .EIO)
    }
    let expected = [32, 32, 1]
    #expect(counts.withLock { $0 } == Array(expected.prefix(failAt)))
    #expect(try FolderCopy.info(lab.destination) == nil)
    #expect(
      try CheckedDirectory(lab.partial).verified().count == expected.prefix(failAt).reduce(0, +))
    let first = try #require(try FolderCopy.info(lab.partial.appending(path: "original-0")))
    try await lab.save(job)
    let resumed = try #require(try FolderCopy.info(lab.destination.appending(path: "original-0")))
    #expect(CopyNode(first) == CopyNode(resumed))
    #expect(try CheckedDirectory(lab.destination).verified().count == entries.count)
  }

  @Test private func offlineOriginalExportCommitsBySizeBeforeLastFile() async throws {
    let lab = try OriginalExportLab()
    defer { lab.clean() }
    let directory = open(lab.output.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
    try #require(directory >= 0)
    defer { close(directory) }
    guard OriginalDurability.localAPFS(directory) else { return }
    let data = Data(repeating: 0x87, count: 4 << 20)
    let names = ["a", "b", "c"]
    for name in names {
      try lab.fixture.install(data, at: EditSession.savedFile(lab.fixture.folder, name))
    }
    let inventory = OfflineInventory(
      originals: Dictionary(
        uniqueKeysWithValues: names.map { ($0, Entry(name: $0, size: Int64(data.count))) }),
      directories: nil, revisions: [:], archive: lab.fixture.folder)
    let job = try OfflineOriginalExport(
      inventory: inventory, source: "batch", selection: nil,
      approved: inventory.estimate(selection: nil))
    let counts = Mutex<[Int]>([])
    let observe: @Sendable (Int) -> Void = { n in counts.withLock { $0.append(n) } }
    try await OriginalDurability.$beforeSync.withValue(observe) {
      try await lab.save(job)
    }
    #expect(counts.withLock { $0 } == [2, 1])
    for name in names {
      #expect(try Data(contentsOf: lab.destination.appending(path: name)) == data)
    }
  }

  @Test private func offlineOriginalExportKeepsSingleFileCommit() async throws {
    let lab = try OriginalExportLab()
    defer { lab.clean() }
    let fail: @Sendable (Int) throws -> Void = { _ in throw POSIXError(.EIO) }
    try await OriginalDurability.$beforeSync.withValue(fail) {
      try await lab.save(lab.batch([lab.fixture.small]))
    }
    #expect(
      try Data(contentsOf: lab.destination.appending(path: lab.fixture.small)) == lab.fixture.second
    )
  }
#endif
