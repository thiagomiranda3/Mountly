import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  extension EditSession {
    fileprivate func seedPlan(for groups: [String: [Entry]]) throws {
      try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
      var originals = [String: Entry]()
      for (folder, entries) in groups {
        for item in entries { originals[folder.appendingRemote(item.name)] = item }
      }
      originalEntries = originals
      originalDirectories = groups.map { .init(path: $0.key, items: $0.value, bytes: 0) }
    }

    fileprivate func snapshotForPlan() -> OfflineInventory {
      OfflineInventory(
        originals: originalEntries, directories: originalDirectories,
        revisions: revisions, archive: archive)
    }
    fileprivate func missingOriginals(selection: Set<String>) throws -> [String] {
      try snapshotForPlan().missing(selection: selection)
    }
  }

  private func offlineFixture(in root: URL) throws -> EditSession {
    var p = Profile()
    p.kind = .dav
    p.host = "127.0.0.1"
    p.name = "Offline plan"
    p.readOnly = false
    p.localEdits = true
    let store = try Storage(Account(p))
    return try EditSession(storage: store, base: root, journals: root)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_OFFLINE_SCALE"] == "1"))
  func oneOfflinePlanInLargeIndex() async throws {
    let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let count = 100_000
    let session = try offlineFixture(in: base)
    let item = "Projects/Notes.txt"
    try await session.seedPlan(for: [
      "": [Entry(name: "Archive", directory: true), Entry(name: "Projects", directory: true)],
      "Archive": (0..<count).map { Entry(name: "Asset\($0).raw", size: 1) },
      "Projects": [Entry(name: "Notes.txt", size: 9)],
    ])
    let inventory = await session.snapshotForPlan()
    let profile = UUID()
    for selection: Set<String> in [[item], ["Projects"], ["Projects", item]] {
      var times = [Int]()
      let before = try ProcessSample()
      for _ in 0..<5 {
        let start = DispatchTime.now().uptimeNanoseconds
        let paths = try await session.missingOriginals(selection: selection)
        times.append(Int(DispatchTime.now().uptimeNanoseconds - start))
        try #require(paths == [item])
      }
      let after = try ProcessSample()
      print(
        "LOCAL_PLAN", selection.sorted(), "siblings", count,
        "median_ns", times.sorted()[2], "cpu_us", after.cpu - before.cpu,
        "memory", Int64(after.memory) - Int64(before.memory))
      var elapsed = [UInt64]()
      for _ in 0..<5 {
        let start = DispatchTime.now().uptimeNanoseconds
        let plan = try await RecoveryIO.read(for: profile) {
          try inventory.estimate(selection: selection)
        }
        elapsed.append(DispatchTime.now().uptimeNanoseconds - start)
        try #require(plan.count == 1 && plan.bytes == 9 && plan.available != nil)
      }
      print(
        "LOCAL_ESTIMATE", selection.sorted(), "siblings", count, "median_ns", elapsed.sorted()[2])
    }
    let saved = EditSession.savedFile(inventory.archive, item)
    for partial in [false, true] {
      if partial { try Data(repeating: 1, count: 9).write(to: saved) }
      let start = DispatchTime.now().uptimeNanoseconds
      let before = try ProcessSample()
      let all = try await RecoveryIO.read(for: profile) { try inventory.estimate(selection: nil) }
      let after = try ProcessSample()
      try #require(all.count == count + (partial ? 0 : 1) && all.bytes == count + (partial ? 0 : 9))
      print(
        "LOCAL_ESTIMATE_ALL", "partial", partial, all.count, "elapsed_ns",
        DispatchTime.now().uptimeNanoseconds - start, "cpu_us", after.cpu - before.cpu,
        "memory", Int64(after.memory) - Int64(before.memory))
    }
  }

  private struct InventorySample {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let items: [String: [Entry]]
    init() throws {
      items = [
        "": [
          Entry(name: "Current", directory: true), Entry(name: "Current2", directory: true),
          Entry(name: "single", size: 12), Entry(name: "Empty", directory: true),
        ],
        "Current": [
          Entry(name: "Sub", directory: true), Entry(name: "Café", size: 31),
          Entry(name: "zero", size: 0),
        ],
        "Current/Sub": [Entry(name: "Nested", size: 160)],
        "Current2": [Entry(name: "Other", size: 4)], "Empty": [],
      ]
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func index(_ receipts: [String: EditSession.Revision] = [:]) -> OfflineInventory {
      var originals = [String: Entry]()
      for (key, entries) in items {
        for entry in entries { originals[key.appendingRemote(entry.name)] = entry }
      }
      return OfflineInventory(
        originals: originals,
        directories: items.map { .init(path: $0.key, items: $0.value, bytes: 0) },
        revisions: receipts, archive: root)
    }
  }

  @Test func offlineSelectionPlanOverlapsAndAliases() throws {
    let f = try InventorySample()
    defer { f.remove() }
    let inventory = f.index()
    let nested = "Current/Sub/Nested"
    let accented = "Current/Café"
    let alias = accented.decomposedStringWithCanonicalMapping
    let direct = try #require(inventory.missing(selection: [alias]).first)
    #expect(direct.utf8.elementsEqual(accented.utf8))
    let selected: Set<String> = ["Current", "Current/Sub", nested, "single", alias]
    let estimate = try inventory.estimate(selection: selected)
    #expect(estimate.count == 3 && estimate.bytes == 203)
    #expect(
      try inventory.orderedMissing(selection: selected, control: DownloadControl())
        == [nested, accented, "single"].sorted())
    #expect(try inventory.estimate(selection: ["Empty", "Current/zero"]).ready)
    #expect(try inventory.estimate(selection: nil).bytes == 207)
    let stored = Data(repeating: 9, count: 160)
    let local = EditSession.savedFile(f.root, nested)
    try stored.write(to: local)
    let remaining = try inventory.estimate(selection: ["Current"])
    #expect(remaining.count == 1 && remaining.bytes == 31)
    #expect(try inventory.estimate(selection: ["Current/Sub"]).ready)
    #expect(try Data(contentsOf: local) == stored)
  }

  @Test func offlinePlanRefusesIncompleteOrUnidentifiedOriginal() async throws {
    let f = try InventorySample()
    defer { f.remove() }
    let inventory = f.index()
    for invalid: Set<String> in [[], ["Current", "Current/missing"], ["./single"], ["/"]] {
      #expect(throws: Failure.self) { try inventory.estimate(selection: invalid) }
    }
    let path = "Current2/Other"
    let receipt = EditSession.Revision(
      local: EditSession.Stamp(bytes: 4, time: timespec()),
      remote: Entry(name: "Other", size: 4), content: Data(repeating: 0, count: 32))
    #expect(throws: Failure.self) { try f.index([path: receipt]).estimate(selection: ["Current2"]) }
    let local = EditSession.savedFile(f.root, path)
    try Data([7]).write(to: local)
    #expect(throws: Failure.self) { try inventory.estimate(selection: [path]) }
    try FileManager.default.removeItem(at: local)
    let external = f.root.appending(path: "target")
    try Data("safe".utf8).write(to: external)
    try FileManager.default.createSymbolicLink(at: local, withDestinationURL: external)
    #expect(throws: Failure.self) { try inventory.missing(selection: ["Current2"]) }
    #expect(try inventory.estimate(selection: ["Current"]).bytes == 191)
    #expect(try Data(contentsOf: external) == Data("safe".utf8))
    let control = DownloadControl()
    control.cancel()
    #expect(throws: CancellationError.self) {
      try inventory.orderedMissing(selection: ["single"], control: control)
    }
    let stopped = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try inventory.estimate(selection: ["Current"])
    }
    await #expect(throws: CancellationError.self) { try await stopped.value }
  }

  @Test func offlinePlanRefusesArchiveLinkOrMissingReceiptInLargeEmptyFolder() throws {
    let f = try InventorySample()
    defer { f.remove() }
    let items = (0..<512).map { Entry(name: "avó-\($0)", size: 2) }
    let originals = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
    func current(_ archive: URL, _ receipts: [String: EditSession.Revision] = [:])
      -> OfflineInventory
    {
      OfflineInventory(
        originals: originals, directories: nil, revisions: receipts, archive: archive)
    }
    let link = f.root.appending(path: "redirect")
    let empty = f.root.appending(path: "empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: empty)
    #expect(throws: Failure.self) { try current(link).estimate(selection: nil) }
    #expect(try current(empty).estimate(selection: nil).count == 512)
    let receipt = EditSession.Revision(
      local: .init(bytes: 2, time: timespec()),
      remote: items[0], content: Data(repeating: 1, count: 32))
    #expect(throws: Failure.self) {
      try current(empty, [items[0].name: receipt]).estimate(selection: nil)
    }
    let saved = EditSession.savedFile(empty, items[0].name.decomposedStringWithCanonicalMapping)
    try Data([1, 2]).write(to: saved)
    #expect(try current(empty).estimate(selection: nil).count == 511)
    try Data([1]).write(to: saved)
    #expect(throws: Failure.self) { try current(empty).estimate(selection: nil) }
    #expect(try Data(contentsOf: saved) == Data([1]))
  }

  @Test func offlinePlanRefusesInconsistentIndexOrByteCount() throws {
    let f = try InventorySample()
    defer { f.remove() }
    let inventory = f.index()
    let missing = OfflineInventory(
      originals: inventory.originals, directories: nil, revisions: [:], archive: f.root)
    #expect(throws: Failure.self) { try missing.estimate(selection: ["Current"]) }
    #expect(try missing.estimate(selection: ["single"]).bytes == 12)
    for size: Int64 in [Int64.max, -1] {
      let source = ["bad": Entry(name: "bad", size: size), "one": Entry(name: "one", size: 1)]
      let invalid = OfflineInventory(
        originals: source, directories: nil, revisions: [:], archive: f.root)
      #expect(throws: Failure.self) { try invalid.estimate(selection: nil) }
    }
  }

  extension EditSession {
    fileprivate func invalidatePlanReceiptSnapshot() {
      // Exercise a same-count write-back without introducing a fake receipt.
      revisions.removeValue(forKey: "absent-\(UUID().uuidString)")
    }
  }

  /// A slow local audit must neither occupy the edit actor nor reserve
  /// the short preview queue. A receipt change invalidates the result.
  func assertOfflineAuditWithdrawal(
    _ session: EditSession, profile: UUID, selected: Set<String>, plan: EditSession.OfflinePlan
  ) async throws {
    let gate = StalledIO()
    defer { gate.release() }
    let paused = Mutex(false)
    let (active, begin) = AsyncStream<Void>.makeStream()
    let first = Task {
      defer { begin.finish() }
      return try await session.auditOffline(selection: selected, plan: plan) { _ in
        let hold = paused.withLock { used in
          if used { return false }
          used = true
          return true
        }
        if hold {
          begin.yield()
          #expect(gate.hold())
        }
      }
    }
    var signals = active.makeAsyncIterator()
    try #require(await signals.next() != nil)
    gate.request()
    let root = try await session.rootURL()
    let concurrent = try await session.offlinePlan(selection: selected)
    #expect(concurrent.ready && concurrent.storedCount == plan.storedCount)
    let (queued, note) = AsyncStream<Void>.makeStream()
    let second = Task {
      defer { note.finish() }
      return try await RecoveryTurns.$queued.withValue({ note.yield() }) {
        try await session.auditOffline(selection: selected, plan: plan) { _ in
          Issue.record("A queued audit read a file while waiting for the same disk")
        }
      }
    }
    var waiting = queued.makeAsyncIterator()
    try #require(await waiting.next() != nil)
    second.cancel()
    await #expect(throws: CancellationError.self) { try await second.value }
    await session.invalidatePlanReceiptSnapshot()
    gate.release()
    await #expect(throws: Failure.self) { try await first.value }
    #expect(try await session.rootURL() == root)
    print("PASS stalled local audit, preview, queued cancellation and changed receipts", profile)
  }

  func assertOfflinePreviewWithdrawal(
    _ session: EditSession, profile: UUID, selected: Set<String>
  ) async throws {
    let gate = StalledIO()
    defer { gate.release() }
    let (active, begin) = AsyncStream<Void>.makeStream()
    let first = Task {
      defer { begin.finish() }
      return try await RecoveryIO.read(for: profile) {
        begin.yield()
        return gate.hold()
      }
    }
    var signals = active.makeAsyncIterator()
    try #require(await signals.next() != nil)
    // Both previews must yield the edit actor even with strict cooperative
    // scheduling. Cancel one and invalidate the other before the disk frees up.
    func preview() async throws -> Task<EditSession.OfflinePlan, Error> {
      let (queued, note) = AsyncStream<Void>.makeStream()
      let task = Task {
        defer { note.finish() }
        return try await RecoveryTurns.$queued.withValue({ note.yield() }) {
          try await session.offlinePlan(selection: selected)
        }
      }
      var pending = queued.makeAsyncIterator()
      try #require(await pending.next() != nil)
      return task
    }
    let cancelled = try await preview()
    let stale = try await preview()
    let control = DownloadControl()
    defer { control.cancel() }
    let (waiting, signal) = AsyncStream<Void>.makeStream()
    let preparation = Task {
      defer { signal.finish() }
      try await RecoveryTurns.$queued.withValue({ signal.yield() }) {
        try await session.prepareOffline(selection: selected, control: control) { _, _ in
          Issue.record("Preparation started before leaving the local scan queue")
        }
      }
    }
    var admissions = waiting.makeAsyncIterator()
    try #require(await admissions.next() != nil)
    gate.request()
    let root = try await session.rootURL()
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    control.pause()
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while control.parkedCount == 0 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(control.parkedCount == 1 && control.monitoredReadCount == 0)
    control.resume()
    try #require(await admissions.next() != nil)
    control.cancel()
    await #expect(throws: CancellationError.self) { try await preparation.value }
    #expect(control.parkedCount == 0 && control.monitoredReadCount == 0)
    await session.invalidatePlanReceiptSnapshot()
    gate.release()
    #expect(try await first.value)
    await #expect(throws: Failure.self) { try await stale.value }
    #expect(try await session.rootURL() == root)
    #expect(try await session.offlinePlan(selection: selected).count > 0)
  }
#endif
