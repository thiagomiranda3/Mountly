import Foundation
import Testing

@testable import MountCore

private struct SelectedDirectory: Sendable {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  var parent: URL { root.appendingPathComponent("selected", isDirectory: true) }
  var moved: URL { root.appendingPathComponent("original", isDirectory: true) }
  var dest: URL { parent.appendingPathComponent("cópia 🌱", isDirectory: false) }
  let storage: Storage

  init() throws {
    var profile = Profile()
    profile.kind = .demo
    profile.name = "Copy"
    storage = try Storage(Account(profile))
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
  }

  func replace() throws {
    let fm = FileManager.default
    try fm.moveItem(at: parent, to: moved)
    try fm.createDirectory(at: parent, withIntermediateDirectories: false)
    try Data("other writer".utf8).write(to: parent.appendingPathComponent("keep"))
  }

  func checkReplacement() throws {
    #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["keep"])
    #expect(
      try Data(contentsOf: parent.appendingPathComponent("keep")) == Data("other writer".utf8))
  }

  func approval() async throws -> CopyApproval {
    let generation = storage.sessionGeneration
    let folder = try await LocalCopyFolder.inspect(parent, freeName: dest.lastPathComponent)
    return CopyApproval(dest, in: folder, from: storage, generation: generation)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}

#if DEBUG
  private func holdCooperativeWorker(_ release: DispatchSemaphore) -> Bool {
    release.wait(timeout: .now() + 2) == .success
  }

  /// Exercise the actual call from the menu, without routing it through a
  /// test executor. Run separately with the strict cooperative pool.
  @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INSPECT_POOL"] == "1"))
  func localCopyInspectionDeliversWhileCooperativePoolIsBusy() async throws {
    try #require(ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] == "1")
    let f = try SelectedDirectory()
    defer { f.remove() }
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let ready = DispatchSemaphore(value: 0)
    let begin = ContinuousClock.now
    let worker = Task.detached(priority: Task.currentPriority) {
      ready.signal()
      return holdCooperativeWorker(release)
    }
    // The CLI probe must enter the menu before releasing the worker.
    // Awaiting the worker's continuation would itself need the pool.
    guard holdCooperativeWorker(ready) else { throw Failure("Test worker failed to start") }
    let start = ContinuousClock.now
    print("DESTINATION ready", begin.duration(to: start))
    let result = try await LocalCopyFolder.$inspecting.withValue(
      {
        guard !Thread.isMainThread else { throw Failure("Destination opened on main thread") }
        print("DESTINATION opened", start.duration(to: .now))
      },
      operation: {
        try await LocalCopyFolder.inspect(f.parent, freeName: f.dest.lastPathComponent)
      })
    MainActor.preconditionIsolated()
    let approval = CopyApproval(
      f.dest, in: result, from: f.storage, generation: f.storage.sessionGeneration)
    guard case .fresh = try await approval.reviewCheckpoint(for: "photos", isFolder: true)
    else { throw Failure("Expected fresh batch while inspecting") }
    MainActor.preconditionIsolated()
    let delivered = start.duration(to: .now)
    release.signal()
    let independent = await worker.value
    #expect(independent)
    try result.requireParent(of: f.dest)
    print("DESTINATION delivered", delivered, "independent", independent)
  }

  @MainActor @Test func localCopyInspectionReleasesTheMenuAndIgnoresAStalledExport() async throws {
    let f = try SelectedDirectory()
    defer { f.remove() }
    // Start the two inspections from the same actor as the menu. Measure
    // each deadline from the request until the folder has actually opened.
    let driver = DispatchQueue(label: "Test.copy.export", qos: .userInitiated)
    let gate = StalledIO()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let export = Task(executorPreference: driver) {
      try await RecoveryIO.perform(for: UUID()) {
        signal.yield()
        signal.finish()
        return gate.hold()
      }
    }
    defer { gate.release() }
    var waiting = started.makeAsyncIterator()
    _ = await waiting.next(isolation: MainActor.shared)
    let (reached, received) = AsyncStream<Void>.makeStream()
    let unblock = StalledIO()
    let read = Task { @MainActor in
      try await LocalCopyFolder.$inspecting.withValue({
        // The folder actually opened while the export was held. Now
        // stall this inspection and let the main actor start another.
        gate.release()
        received.yield()
        received.finish()
        guard !Thread.isMainThread, unblock.hold() else {
          throw Failure("Destination inspection stalled the UI")
        }
      }) {
        defer { received.finish() }
        gate.request()
        return try await LocalCopyFolder.inspect(f.parent, freeName: f.dest.lastPathComponent)
      }
    }
    defer { unblock.release() }
    var inspecting = reached.makeAsyncIterator()
    _ = await inspecting.next(isolation: MainActor.shared)
    MainActor.preconditionIsolated()
    let other = Task { @MainActor in
      try await LocalCopyFolder.$inspecting.withValue({
        guard !Thread.isMainThread else { throw Failure("Second inspection ran on the UI") }
        unblock.release()
      }) {
        unblock.request()
        return try await LocalCopyFolder.inspect(f.root)
      }
    }
    _ = try await other.value
    _ = try await read.value
    #expect(try await export.value)
  }

  @Test func localCopyCanceledOrReplacedDuringInspection() async throws {
    let f = try SelectedDirectory()
    defer { f.remove() }
    let cancelled = Task {
      try await LocalCopyFolder.$inspecting.withValue({
        withUnsafeCurrentTask { $0?.cancel() }
      }) { try await f.approval() }
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    await #expect(throws: Failure.self) {
      try await LocalCopyFolder.$inspecting.withValue(
        { try f.replace() },
        operation: {
          try await f.approval()
        })
    }
    try f.checkReplacement()
  }
#endif

@Test func copyApprovalChecksAliasSessionNameAndOwner() async throws {
  let f = try SelectedDirectory()
  defer { f.remove() }
  let fm = FileManager.default
  let link = f.root.appendingPathComponent("alias")
  try fm.createSymbolicLink(at: link, withDestinationURL: f.parent)
  let fromLink = try await LocalCopyFolder.inspect(link)
  try fromLink.validate()
  let existing = f.parent.appendingPathComponent("existing")
  try fm.createSymbolicLink(at: existing, withDestinationURL: f.dest)
  await #expect(throws: Failure.self) {
    try await LocalCopyFolder.inspect(f.parent, freeName: "existing")
  }
  let copy = try await f.approval()
  let other = try Storage(Account(f.storage.profile))
  #expect(throws: Failure.self) { try copy.validate(other, f.dest) }
  #expect(throws: Failure.self) { try copy.validate(f.storage, existing) }
  try fm.removeItem(at: link)
  try fm.createSymbolicLink(at: link, withDestinationURL: f.root)
  #expect(throws: Failure.self) { try fromLink.validate() }
  f.storage.resetSession()
  await #expect(throws: Failure.self) {
    try await f.storage.download(
      "Leia-me.txt", to: f.dest, control: DownloadControl(), verifiedCopy: true, approval: copy
    ) { _, _ in }
  }
  #expect(try fm.contentsOfDirectory(atPath: f.parent.path) == ["existing"])
}

@Test(arguments: [false, true], [false, true])
func copyApprovalRefusesAReplacementAfterReadingTheSource(folder: Bool, replace: Bool) async throws
{
  let f = try SelectedDirectory()
  defer { f.remove() }
  let approval = try await f.approval()
  let action: @Sendable (Int64, Int64) async -> Void = { done, total in
    if replace && done == total && done > 0 && !FileManager.default.fileExists(atPath: f.moved.path)
    {
      do { try f.replace() } catch { Issue.record(error) }
    }
  }
  do {
    if folder {
      try await f.storage.downloadFolder(
        "", to: f.dest, control: DownloadControl(),
        selection: ["Leia-me.txt": false], approval: approval, progress: action)
    } else {
      try await f.storage.download(
        "Leia-me.txt", to: f.dest, control: DownloadControl(), verifiedCopy: true,
        approval: approval, progress: action)
    }
    try #require(!replace)
    let result = folder ? f.dest.appendingPathComponent("Leia-me.txt") : f.dest
    #expect(try Data(contentsOf: result) == Demo.hello)
  } catch is Failure where replace {
    try f.checkReplacement()
    #expect(
      !FileManager.default.fileExists(
        atPath: f.moved.appendingPathComponent(f.dest.lastPathComponent).path))
  }
}

@Test func copyApprovalKeepsCheckpointWhenParentChangesBeforePublish() async throws {
  let f = try SelectedDirectory()
  defer { f.remove() }
  var p = Profile()
  p.kind = .s3
  p.bucket = "test"
  p.name = "S3"
  let folder = try await LocalCopyFolder.inspect(f.parent)
  let bytes = Data("completed".utf8)
  let entry = Entry(name: "object", size: Int64(bytes.count), etag: "\"v1\"")
  let checkpoint = try await CopyCheckpoint(
    profile: p, path: entry.name, entry: entry, destination: f.dest, selected: folder)
  try checkpoint.append(bytes)
  try checkpoint.save()
  try f.replace()
  #expect(throws: Failure.self) { try checkpoint.publish(to: f.dest, selected: folder) }
  try f.checkReplacement()
  let partial = f.moved.appendingPathComponent(CopyCheckpoint.folder(for: f.dest).lastPathComponent)
  #expect(try Data(contentsOf: partial.appendingPathComponent("content")) == bytes)
}

#if DEBUG
  @MainActor func checkCloudRead(_ label: String, _ work: @MainActor () async throws -> Void)
    async throws
  {
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let ready = DispatchSemaphore(value: 0)
    let worker = Task.detached(priority: Task.currentPriority) {
      ready.signal()
      return holdCooperativeWorker(release)
    }
    guard holdCooperativeWorker(ready) else { throw Failure("Test worker failed to start") }
    let start = ContinuousClock.now
    try await work()
    MainActor.preconditionIsolated()
    let delivered = start.duration(to: .now)
    release.signal()
    let independent = await worker.value
    print("CLOUD", label, "delivered", delivered, "independent", independent)
    #expect(independent, "Waited for the Swift worker during \(label)")
  }

  /// Separate process from the destination test. A single Swift worker
  /// starts an unrelated request and stays occupied until the UI gets its
  /// answer, or until the safety timeout fires.
  @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INSPECT_POOL"] == "1"))
  func cloudSelectionDeliversWhileCooperativePoolIsBusy() async throws {
    try #require(ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] == "1")
    let f = try SelectedDirectory()
    defer { f.remove() }
    let document = f.dest
    let client = f.parent.appendingPathComponent("config.json")
    try Data("Visible".utf8).write(to: document, options: .withoutOverwriting)
    try Data(googleDriveRegistration.utf8).write(to: client, options: .withoutOverwriting)

    try await checkCloudRead("selection") {
      let file = try await LocalCopyFolder.$inspecting.withValue({
        guard !Thread.isMainThread else { throw Failure("Document opened on main thread") }
      }) {
        try await CloudCopySource.select(document, for: .dropbox)
      }
      #expect(file.size == 7)
    }
    try await checkCloudRead("client") {
      let registration = try await GoogleDriveRegistration(client)
      #expect(registration.id == googleDriveFixtureID)
    }
    let registration = try await GoogleDriveRegistration(client)
    try await checkCloudRead("consent") {
      let verified = try await registration.open()
      #expect(verified.id == googleDriveFixtureID)
    }
    try await checkHistoryWhilePoolIsBusy()
  }
#endif
