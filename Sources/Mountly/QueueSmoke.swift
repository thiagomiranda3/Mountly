#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor private func exerciseCopyCounters(_ model: Manager) async throws {
    let id = UUID()
    let first = DownloadControl()
    let second = DownloadControl()
    let next = DownloadControl()
    defer {
      model.copies[id] = nil
      model.secondaryCopies[id] = nil
    }
    model.copies[id] = CopyJob(id: id, path: "first", control: first)
    model.secondaryCopies[id] = CopyJob(id: id, path: "second", control: second)
    let left = model.copyUpdates(id, control: first)
    let right = model.copyUpdates(id, control: second, secondary: true)
    left.report(4, 10)
    right.report(12, 20)
    await withCheckedContinuation { ready in DispatchQueue.main.async { ready.resume() } }
    guard model.copies[id]?.done == 4, model.secondaryCopies[id]?.done == 12 else {
      throw Failure("Misdirected progress")
    }
    let checking = CopyPhase.checkingPrefix(checked: 2, saved: 4)
    model.updateCopy(id, phase: checking, control: first)
    model.updateCopy(id, phase: .waitingForReader, control: second, secondary: true)
    model.updateCopy(id, phase: .transferring, control: first, secondary: true)
    let totals = VolumeTransferSummary(
      copy: model.copies[id], other: model.secondaryCopies[id], uploads: [:]
    ).progress
    guard model.copies[id]?.phase == checking,
      model.secondaryCopies[id]?.phase == .waitingForReader,
      totals.completed == 16, totals.total == 30, totals.remaining == nil
    else { throw Failure("Copy verification affected the wrong job or counted saved bytes twice") }
    left.report(10, 10)
    right.report(20, 20)
    model.copies[id] = CopyJob(id: id, path: "next", control: next)
    left.finish()
    right.finish()
    model.updateCopy(id, phase: checking, control: first)
    model.updateCopy(id, phase: .transferring, control: second, secondary: true)
    left.report(15, 15)
    await withCheckedContinuation { ready in DispatchQueue.main.async { ready.resume() } }
    guard model.copies[id]?.done == 0, model.secondaryCopies[id]?.done == 20,
      model.copies[id]?.phase == .transferring, model.secondaryCopies[id]?.phase == .transferring
    else {
      throw Failure("A late counter reached a replacement job")
    }
    print("PASS independent progress and rejected late UI counters")
  }

  @MainActor func exerciseCopyQueue(_ model: Manager, source: Storage, under root: URL) async throws
  {
    let fm = FileManager.default
    try await exerciseCopyCounters(model)
    let volume = source.profile.id
    func task(_ name: String) async throws -> QueuedAdditions {
      let target = root.appendingPathComponent(name)
      try fm.createDirectory(at: target, withIntermediateDirectories: true)
      let plan = try await TransferPreview.load(from: .remote(source, ""), to: .local(target))
      let indices = try await plan.matching(action: .create, query: "Leia-me.txt")
      let selected = try await plan.selectAdditions(indices)
      guard selected.count == 1, selected.bytes < 4096 else {
        throw Failure("Unexpected selection")
      }
      return try await selected.prepare().queued()
    }
    func path(_ task: QueuedAdditions) -> URL { task.target.appendingPathComponent("Leia-me.txt") }
    func present(_ task: QueuedAdditions) -> Bool { fm.fileExists(atPath: path(task).path) }
    func settle() async throws {
      for _ in 0..<200 where model.busy {
        try await Task.sleep(for: .milliseconds(25))
      }
      guard !model.busy, model.copyQueue.active == nil else { throw Failure("Copy queue blocked") }
    }

    // Start with independent, disposable tickets. Hold the actual lookup
    // so pause, reorder and removal land before any copy has been claimed.
    let held = try await task("Held")
    let jump = try await task("Earlier")
    try await model.enqueue(held)
    try await model.enqueue(jump)
    let savedAlert = model.alert
    func suspended(_ action: @MainActor () async throws -> Void) async throws {
      let gate = DispatchSemaphore(value: 0)
      let (started, signal) = AsyncStream<Void>.makeStream()
      let pending = LocalCopyFolder.$inspecting.withValue({
        signal.yield()
        guard !Thread.isMainThread, gate.wait(timeout: .now() + 15) == .success else {
          throw Failure("Held lookup stalled the queue")
        }
      }) {
        model.startCopyQueue()
        return model.queueInspection?.task
      }
      guard let pending else { throw Failure("No destination check") }
      let completion = Task {
        await pending.value; signal.finish()
      }
      defer { gate.signal() }
      var reached = false
      for await _ in started { reached = true; break }
      guard reached, model.copyQueue.next?.id == held.id, model.copyQueue.active == nil,
        model.copies[volume] == nil, model.busy
      else { throw Failure("The queue claimed a copy before checking its destination") }
      try await action()
      gate.signal()
      await completion.value
    }
    try await suspended { model.copyQueue.pause() }
    guard !model.busy, !present(held), !present(jump), model.queueInspection == nil,
      model.copyQueue.waiting.map(\.id) == [held.id, jump.id]
    else { throw Failure("Pause during destination validation lost a ticket") }
    let blocker = DownloadControl()
    try await suspended {
      model.secondaryCopies[volume] = CopyJob(id: volume, path: "busy", control: blocker)
    }
    guard model.secondaryCopies[volume]?.control === blocker, model.alert != nil,
      !model.copyQueue.running, model.copyQueue.active == nil, !present(held)
    else { throw Failure("Late secondary copy was ignored") }
    model.secondaryCopies[volume] = nil
    model.alert = nil
    model.queuedCopyStarted = { _, control in control.pause() }
    defer { model.queuedCopyStarted = nil }
    try await suspended {
      model.copyQueue.move(jump.id, earlier: true)
      for _ in 0..<250 where model.copyQueue.active == nil {
        try await Task.sleep(for: .milliseconds(10))
      }
      guard model.copyQueue.active?.id == jump.id, model.copies[volume] != nil else {
        throw Failure("Reordered queue did not start while an obsolete lookup was blocked")
      }
      model.copyQueue.pause()
    }
    model.queuedCopyStarted = nil
    guard let next = model.copies[volume], model.alert == nil else {
      throw Failure("Obsolete destination result cancelled the new ticket")
    }
    next.control.resume()
    try await settle()
    guard present(jump), !present(held), model.copyQueue.waiting.map(\.id) == [held.id] else {
      throw Failure("Reordered transfer wrote to the wrong destination")
    }
    try await suspended { model.copyQueue.remove(held.id) }
    guard !present(held), !model.busy, model.copyQueue.isEmpty, model.alert == nil else {
      throw Failure("Removed ticket started after validation")
    }
    model.alert = savedAlert
    print("PASS held queue lookup, pause, late copy, reorder, independent start and removal")

    let a = try await task("Studio")
    let b = try await task("Fotos de viagem 2026")
    let c = try await task("Documentos do projeto e anexos do cliente")
    let d = try await task("Archive")
    for item in [a, b, c] { try await model.enqueue(item) }
    try capture(Panel(model: model, closePanel: {}), "queue-indicator")
    try capture(CopyQueueSection(model: model).frame(width: 336).padding(12), "copy-queue")
    try await model.enqueue(d)
    try capture(CopyQueueSection(model: model).frame(width: 336).padding(12), "queue-pages")
    model.copyQueue.remove(d.id)
    try capture(
      CopyQueueSection(model: model, query: "fotos").frame(width: 336).padding(12), "queue-filter")
    model.copyQueue.move(b.id, earlier: true)
    try await Task.sleep(for: .milliseconds(80))
    guard !model.busy, !present(a), !present(b) else { throw Failure("Early queue start") }

    // A busy independent job must keep every queue entry intact.
    let original = model.alert
    model.copies[volume] = CopyJob(id: volume, path: "other", control: DownloadControl())
    model.startCopyQueue()
    guard model.copyQueue.active == nil, !model.copyQueue.running,
      model.copyQueue.waiting.count == 3, model.alert != nil
    else { throw Failure("Started despite busy volume") }
    model.copies[volume] = nil
    model.alert = nil
    model.queuedCopyStarted = { _, control in control.pause() }
    model.startCopyQueue()
    await model.queueInspection?.task.value
    model.queuedCopyStarted = nil
    guard model.copyQueue.active?.id == b.id, let job = model.copies[volume] else {
      throw Failure("Wrong first queue item")
    }
    try await model.enqueue(d)
    try capture(CopyQueueSection(model: model).frame(width: 336).padding(12), "queue-running")
    model.copyQueue.pause()
    job.control.resume()
    try await settle()
    guard present(b), !present(a), !present(c), !present(d), model.alert == nil,
      model.copyQueue.waiting.map(\.id) == [a.id, c.id, d.id]
    else { throw Failure("Pause after current failed") }

    try Data("mine".utf8).write(to: path(c))
    model.startCopyQueue()
    try await settle()
    guard present(a), !present(d), model.alert != nil, !model.copyQueue.running,
      model.copyQueue.waiting.map(\.id) == [d.id],
      try Data(contentsOf: path(a)) == Data(contentsOf: path(b)),
      try Data(contentsOf: path(c)) == Data("mine".utf8)
    else { throw Failure("Queue did not stop after external edit") }
    model.alert = nil
    model.startCopyQueue()
    try await settle()
    guard present(d), model.copyQueue.isEmpty, model.alert == nil else {
      throw Failure("Explicit queue resume failed")
    }

    let stale = try await task("Session")
    try await model.enqueue(stale)
    model.dropQueuedCopies(volume)
    guard model.copyQueue.isEmpty && !present(stale) else { throw Failure("Stale queue retained") }
    model.alert = original
    print(
      "PASS copy queue, no early start, busy, order, pause, external change, resume and release")
  }
#endif
