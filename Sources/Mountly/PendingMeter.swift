#if DEBUG
  import MountCore
  import SwiftUI
  import Synchronization

  enum PendingMeter {
    @TaskLocal static var readingIndicators: (@Sendable () throws -> Void)?
    @MainActor static var rendered = 0
    @MainActor static var historyLoaded: (total: Int, rows: Int)?
    @MainActor static func waitForRows(after: Int, view: NSView) async throws {
      let limit = ContinuousClock.now + .seconds(6)
      while rendered == after && ContinuousClock.now < limit {
        try await Task.sleep(for: .milliseconds(5))
      }
      guard rendered > after else { throw Failure("Pending rows were not presented") }
      await Task.yield()
      view.layoutSubtreeIfNeeded()
    }

    static var opened: Int { PendingPage.opened }
    static func cpu() -> Int {
      var usage = rusage()
      _ = getrusage(RUSAGE_SELF, &usage)
      return Int(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
        + Int(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
    }

    @MainActor static func burst(_ model: Manager, count: Int) async throws {
      let fm = FileManager.default
      var slow = Profile()
      slow.kind = .demo
      slow.name = "Pending demo"
      var active = Profile()
      active.kind = .demo
      active.name = "Active demo"
      let root = Journal.root
      let folder = root.appendingPathComponent(slow.id.uuidString)
      guard root.lastPathComponent == "TestPending", (1...10_000).contains(count),
        !fm.fileExists(atPath: folder.path),
        root.deletingLastPathComponent().standardizedFileURL.path
          == EditSession.root.standardizedFileURL.path
      else { throw Failure("Missing isolated pending directory") }
      try model.save(Account(slow))
      try model.save(Account(active))
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? fm.removeItem(at: folder) }
      // Count only. The menu must not open one database per record.
      for _ in 0..<count {
        guard mkdir(folder.appendingPathComponent(UUID().uuidString).path, 0o700) == 0 else {
          throw Failure("Could not prepare pending count")
        }
      }
      model.refreshPending()
      await model.waitForPending()
      guard model.pendingCount(slow.id) == count, model.pendingCount(active.id) == 0 else {
        throw Failure("Stale initial count")
      }
      let stable = model.pendingGeneration(slow.id)
      let delivered = model.pendingGeneration(active.id)
      let start = ContinuousClock.now
      let initial = cpu()
      let opened = Self.opened
      for i in 0..<32 {
        model.changed(active.id, UploadEvent(id: UUID(), path: "file-\(i)", stage: .confirmed))
      }
      let elapsed = start.duration(to: .now)
      let work = cpu() - initial
      await model.waitForPending()
      let settled = start.duration(to: .now)
      guard model.pendingGeneration(slow.id) == stable,
        model.pendingGeneration(active.id) == delivered + 1,
        model.pendingCount(slow.id) == count, model.pendingCount(active.id) == 0,
        opened == Self.opened
      else { throw Failure("Unexpected work after a burst") }
      print(
        "COUNT_BURST folders=\(count) events=32 main=\(elapsed) cpu_us=\(work) settled=\(settled) opened=\(Self.opened - opened)"
      )
      try await checkActions(model, slow: slow.id, active: active.id)
      try await checkRecoveryCancellation(model, slow: slow.id, active: active.id)
      try fm.removeItem(at: folder)
      model.refreshPending()
      try model.remove(slow.id)
      try model.remove(active.id)
      await model.waitForPending()
      guard model.pending[slow.id] == nil, model.pending[active.id] == nil,
        model.pendingGeneration(slow.id) == 0, model.pendingGeneration(active.id) == 0
      else {
        throw Failure("Removed profile reappeared")
      }
      print(
        "PASS one scan for 32 completed writes, unrelated volume unchanged and removed profiles retired"
      )
    }

    @MainActor private static func checkActions(_ model: Manager, slow: UUID, active: UUID)
      async throws
    {
      let (entered, ready) = AsyncStream<Void>.makeStream()
      let release = DispatchSemaphore(value: 0)
      guard
        let task = model.runPendingAction(
          slow, status: "Test pending action",
          operation: {
            try await RecoveryIO.perform(for: slow) {
              ready.yield()
              ready.finish()
              guard release.wait(timeout: .now() + 10) == .success else {
                throw Failure("Recovery blocked the menu")
              }
            }
          })
      else { throw Failure("Pending action refused") }
      defer { release.signal() }
      for await _ in entered { break }
      guard !model.canReviewPending(slow), model.canReviewPending(active),
        model.runPendingAction(slow, status: "Duplicate", operation: {}) == nil,
        let other = model.runPendingAction(
          active, status: "Independent",
          operation: {
            try await RecoveryIO.perform(for: active) {
              try Task.checkCancellation()
            }
          })
      else { throw Failure("Recovery action missed or blocked another connection") }
      await other.value
      guard !model.canReviewPending(slow), model.canReviewPending(active) else {
        throw Failure("Another volume ended a recovery action")
      }
      let marker = UUID()
      model.changed(active, UploadEvent(id: marker, path: "local", stage: .receiving))
      guard !model.canReviewPending(active) else {
        throw Failure("Discard accepted an active writer")
      }
      model.changed(active, UploadEvent(id: marker, path: "local", stage: .confirmed))
      await model.waitForPending()
      release.signal()
      await task.value
      guard model.alert == nil, model.canReviewPending(slow), model.canReviewPending(active) else {
        throw Failure("Recovery did not release the volume")
      }
      print(
        "PASS held local action excluded a second operation on that volume, another connection and the menu remained free"
      )
    }

    @MainActor private static func checkRecoveryCancellation(
      _ model: Manager, slow: UUID, active: UUID
    ) async throws {
      let panel = HeldFilePanel()
      guard
        let first = model.runRecovery(
          slow,
          operation: {
            _ = try await model.chooseURL(panel, for: slow)
            throw Failure("Cancelled selection continued")
          })
      else { throw Failure("Could not start recovery") }
      defer { panel.finish(nil) }
      try await panel.waitUntilShown()
      guard model.busy, !model.canReviewPending(slow), model.canReviewPending(active),
        model.runRecovery(slow, operation: {}) == nil, panel.focuses == 1,
        model.runPendingAction(slow, status: "Duplicate", operation: {}) == nil,
        let other = model.runRecovery(active, operation: {})
      else { throw Failure("Recovery panel lost exclusivity or stopped another volume") }
      await other.value
      model.cancelRecovery(active)
      guard !first.isCancelled, !panel.cancelled else {
        throw Failure("Cancelled a different disk")
      }
      model.cancelRecovery(slow)
      model.cancelRecovery(slow)
      guard first.isCancelled, !model.canReviewPending(slow) else {
        throw Failure("Cancellation released the task before cleanup")
      }
      await first.value
      guard panel.cancelled, model.alert == nil, model.recoveryJobs.isEmpty,
        model.filePanels[slow] == nil, model.canReviewPending(slow), !model.busy
      else { throw Failure("Recovery did not relinquish the panel after cancellation") }
      print(
        "PASS recovery cancellation retained the panel through cleanup, independent disk available")
      let destination = HeldFilePanel()
      defer { destination.finish(nil) }
      guard
        let task = model.savePending(
          destination, id: slow,
          operation: { _, _ in
            throw Failure("A cancelled export should not open a file")
          })
      else { throw Failure("Could not start a pending export") }
      try await destination.waitUntilShown()
      guard model.recoveryJobs[slow]?.requiresMount == false, model.busy,
        model.canReviewPending(active), !model.canReviewPending(slow)
      else { throw Failure("A local pending export requires a mounted volume") }
      model.cancelRecovery(slow)
      await task.value
      guard destination.cancelled, model.alert == nil, model.filePanels.isEmpty,
        model.recoveryJobs.isEmpty, model.canReviewPending(slow), !model.busy
      else { throw Failure("Pending export cancellation left work behind") }
      print("PASS pending export cancelled while unmounted, no work or panel retained")
    }

    @MainActor private static func checkIndicators(
      _ profile: Profile, count: Int
    ) async throws {
      let storage = try Storage(Account(profile, secret: "test-only"))
      let reader = FinderIndicators()
      let requests = await storage.statistics().requests
      let scans = Mutex(0)
      let instance = UUID()
      func read(_ id: UUID) async throws {
        _ = try await reader.journal(
          storage, instance: id, generation: storage.sessionGeneration, count: count)
      }
      let markRead: @Sendable () throws -> Void = {
        guard !Thread.isMainThread else { throw Failure("Read indicators on main thread") }
        scans.withLock { $0 += 1 }
      }
      try await $readingIndicators.withValue(markRead) {
        try await read(instance)
        try await read(instance)
        reader.pendingChanged([UUID()])
        try await read(instance)
        guard scans.withLock({ $0 }) == 1 else { throw Failure("Reopened a cached preview") }
        storage.resetSession()
        try await read(instance)
        let replacement = UUID()
        try await read(replacement)
        reader.pendingChanged([profile.id])
        try await read(replacement)
        guard scans.withLock({ $0 }) == 4 else { throw Failure("Reused stale indicators") }
      }
      reader.pendingChanged([profile.id])
      do {
        let interrupt: @Sendable () -> Void = { storage.resetSession() }
        try await $readingIndicators.withValue(interrupt) {
          try await read(instance)
        }
        throw Failure("Accepted a preview from a previous session")
      } catch let error as Failure where error.status == 502 {}
      guard await storage.statistics().requests == requests else {
        throw Failure("Finder preview fetched remote data")
      }
      print(
        "PASS Finder indicators reused locally, invalidated on session, remount and journal change")
    }

    @MainActor static func run(_ model: Manager, count: Int) async throws {
      let fm = FileManager.default
      var p = Profile()
      p.kind = .ftp
      p.host = "127.0.0.1"
      p.allowPlain = true
      p.name = "Pending-Test"
      p.readOnly = false
      p.user = "fixture"
      let id = p.id
      let target = Journal.root.appendingPathComponent(id.uuidString)
      guard (1...5000).contains(count),
        Journal.root.lastPathComponent == "TestPending", !fm.fileExists(atPath: target.path)
      else { throw Failure("Missing isolated pending directory") }
      guard p.needsFTPConfirmation && !p.canWrite else { throw Failure("Unreviewed FTP writer") }
      // Only this disposable loopback profile owns the test journal.
      p.exclusiveFTPWriter = true
      defer {
        model.copies[id] = nil
        try? fm.removeItem(at: target)
      }
      for i in 0..<count {
        let job = try Journal(
          profile: p, path: "Projeto-\(i)/Documento de teste \(i).txt", size: 5, version: "")
        try Data("local".utf8).write(to: job.file)
      }
      try await checkIndicators(p, count: count)
      model.applyPending([.init(id, count)])
      let previous = rendered
      let initial = Self.opened
      let began = ContinuousClock.now
      let before = cpu()
      let view = NSHostingView(
        rootView: ScrollView {
          VStack(alignment: .leading, spacing: 12) { PendingRows(model: model, id: id) }
        }.frame(width: 336, height: 240).padding(16).background(
          Color(nsColor: .windowBackgroundColor)))
      view.frame.size = view.fittingSize
      view.layoutSubtreeIfNeeded()
      try await waitForRows(after: previous, view: view)
      let first = began.duration(to: .now)
      let cpuFirst = cpu() - before
      try await Task.sleep(for: .milliseconds(150))
      let listed = Self.opened - initial
      let updating = ContinuousClock.now
      let start = cpu()
      var job = CopyJob(id: id, path: "Documento", control: DownloadControl(), total: 100)
      for step in 1...12 {
        job.done = Int64(step)
        model.copies[id] = job
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        _ = view.fittingSize
        try await Task.sleep(for: .milliseconds(10))
      }
      let wall = updating.duration(to: .now)
      let cpuActive = cpu() - start
      let extra = Self.opened - initial - listed
      print(
        "PENDING count=\(count) first=\(first) cpu_us=\(cpuFirst) opened=\(listed) redraw=\(wall) cpu_us=\(cpuActive) reopened=\(extra)"
      )
      guard listed == min(count, PendingPage.limit), extra == 0 else {
        throw Failure("Redraw reopened a pending journal")
      }
      let peer = UUID()
      let old = model.pendingGeneration(id)
      for n in 1...16 {
        model.applyPending([.init(peer, n)])
        view.layoutSubtreeIfNeeded()
        await Task.yield()
      }
      try await Task.sleep(for: .milliseconds(80))
      guard model.pendingGeneration(id) == old, Self.opened == initial + listed else {
        throw Failure("A different profile reopened the current page")
      }
      print("PASS no pending files reopened during 16 updates to another volume")
      try savePreview(view, name: "pending-page")
      let reload = rendered
      // The folder count can stay the same while a record changes.
      model.applyPending([.init(id, count)])
      try await waitForRows(after: reload, view: view)
      guard Self.opened == initial + 2 * listed else {
        throw Failure("Expected exactly one reload of the visible page")
      }
      print("PASS pending rows, zero reopens on progress and one page on explicit refresh")
      let env = ProcessInfo.processInfo.environment
      if let seconds = env["MOUNTLY_PENDING_IDLE"].flatMap(Int.init), (1...300).contains(seconds) {
        model.copies[id] = nil
        try await Task.sleep(for: .seconds(1))
        let openedBefore = opened
        let start = cpu()
        var before = rusage()
        _ = getrusage(RUSAGE_SELF, &before)
        try await Task.sleep(for: .seconds(seconds))
        var after = rusage()
        _ = getrusage(RUSAGE_SELF, &after)
        let delta = cpu() - start
        guard opened == openedBefore else { throw Failure("Idle recovery view reopened journals") }
        print("IDLE pending seconds=\(seconds) cpu_us=\(delta) maxrss=\(before.ru_maxrss)...\(after.ru_maxrss) journal_reads=0")
      }
      withExtendedLifetime(view) {}
      try await checkHistory(model)
    }

    @MainActor static func checkHistory(_ model: Manager) async throws {
      var p = Profile()
      p.name = "Recovery preview"
      p.kind = .dav
      p.host = "127.0.0.1"
      p.port = 9999
      p.allowPlain = true
      p.user = "fixture"
      p.localEdits = true
      p.readOnly = false
      let storage = try Storage(Account(p, secret: "fixture"))
      let edits = try await EditSession.previewHistory(storage)
      defer { try? FileManager.default.removeItem(at: EditSession.directory(p.id)) }
      historyLoaded = nil
      let view = NSHostingView(
        rootView: RecoveryList(model: model, session: edits, id: p.id, back: {})
          .padding(16).frame(width: 368).background(Color(nsColor: .windowBackgroundColor)))
      view.frame.size = view.fittingSize
      view.layoutSubtreeIfNeeded()
      let deadline = ContinuousClock.now + .seconds(10)
      while historyLoaded == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      guard let loaded = historyLoaded, loaded.total == 25,
        loaded.rows == EditSession.RecoveryPage.limit
      else {
        throw Failure("Missing first recovery page")
      }
      await Task.yield()
      view.frame.size = view.fittingSize
      view.layoutSubtreeIfNeeded()
      try savePreview(view, name: "recovery-page")
      historyLoaded = nil
      for _ in 0..<16 {
        model.objectWillChange.send()
        await Task.yield()
        view.layoutSubtreeIfNeeded()
      }
      try await Task.sleep(for: .milliseconds(100))
      guard historyLoaded == nil, await storage.statistics().requests == 0 else {
        throw Failure("Recovery menu rescanned local history or contacted the server")
      }
      withExtendedLifetime(view) {}
      print(
        "PASS recovery page opened 12 of 25 records, no reload on 16 updates or remote requests")
    }
  }
#endif
