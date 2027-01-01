#if DEBUG || MOUNTLY_BENCH
  import AppKit
  import MountCore

  /// No system panel or real clipboard is shown by the test.
  @MainActor final class HeldFilePanel: MountFilePanel {
    private let start = AsyncStream<Void>.makeStream()
    private var reply: CheckedContinuation<URL?, Never>?
    private(set) var focuses = 0
    private(set) var cancelled = false

    func selectedURL() async -> URL? {
      let limit = Task {
        try await Task.sleep(for: .seconds(12))
        finish(nil)
      }
      defer { limit.cancel() }
      return await withCheckedContinuation {
        reply = $0
        start.continuation.yield()
        start.continuation.finish()
      }
    }
    func waitUntilShown() async throws {
      let signal = start.continuation
      let limit = Task {
        try await Task.sleep(for: .seconds(12))
        signal.finish()
      }
      defer { limit.cancel() }
      for await _ in start.stream { return }
      throw Failure("Panel never opened")
    }
    func focusPanel() { focuses += 1 }
    func cancelPanel() {
      cancelled = true
      finish(nil)
    }
    func finish(_ url: URL?) {
      let continuation = reply
      reply = nil
      continuation?.resume(returning: url)
    }
  }
#endif

#if DEBUG
  @MainActor func checkOfflineBatchExport(
    _ model: Manager, id: UUID, session: EditSession, batch: OfflineServerBatch, local: URL
  ) async throws {
    let folder = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let output = folder.appending(path: "Changes")
    let panel = HeldFilePanel()
    let filter = try await OfflineBatchPicker(OfflineBatchChoice(batch)).filtered(
      by: "relatorio", checkedOnly: false)
    guard filter.hidden == 1, filter.export == nil else { throw Failure("Hidden selection") }
    try capture(
      OfflineBatchOffer(list: filter) { _ in }.padding(16).frame(width: 335),
      "offline-batch-filter")
    let limited = try await filter.applying(.only)
    guard var choice = limited.export else { throw Failure("Missing selection") }
    guard choice.count == 1, choice.size == 6, choice.estimatedBytes == 12,
      let action = model.saveOfflineServer(choice, id: id, session: session, panel: panel)
    else { throw Failure("Incorrect export budget") }
    try await panel.waitUntilShown()
    choice.selectAll(true)
    guard model.saveOfflineServer(choice, id: id, session: session, panel: HeldFilePanel()) == nil
    else { throw Failure("A second panel replaced the approved scope") }
    panel.finish(output)
    await action.value
    for _ in 0..<500 where model.copies[id] != nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard model.alert == nil, model.copies[id] == nil,
      try fm.contentsOfDirectory(atPath: output.path) == ["Relatório.txt"],
      try Data(contentsOf: output.appending(path: "Relatório.txt")) == Data("server".utf8),
      try Data(contentsOf: local) == Data("changed locally".utf8)
    else {
      let names = (try? fm.contentsOfDirectory(atPath: output.path)) ?? []
      throw Failure(
        "Unexpected file in server differences, entries=\(names), active=\(model.copies[id] != nil), message=\(model.alert ?? "-"), last=\(model.history.first?.text ?? "-")"
      )
    }
    print(
      "PASS offline batch chooser, frozen subset, traffic budget, separate folder and local draft")
  }

  @MainActor func checkOfflineServerExport(
    _ model: Manager, id: UUID, session: EditSession, version: OfflineServerCopy, local: URL
  ) async throws {
    let destination = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: destination) }
    let history = model.history.first?.text
    let cancelled = HeldFilePanel()
    guard
      let selection = model.saveOfflineServer(
        version, id: id, session: session, panel: cancelled)
    else { throw Failure("Missing offline chooser") }
    try await cancelled.waitUntilShown()
    guard model.saveOfflineServer(version, id: id, session: session, panel: HeldFilePanel()) == nil,
      cancelled.focuses == 1
    else { throw Failure("Second offline chooser was not rejected") }
    model.cancelRecovery(id)
    await selection.value
    guard cancelled.cancelled, model.filePanels[id] == nil, model.copies[id] == nil,
      model.history.first?.text == history, model.alert == nil
    else { throw Failure("Cancelled export left a copy or warning") }

    for collision in [true, false] {
      let panel = HeldFilePanel()
      guard
        let action = model.saveOfflineServer(
          version, id: id, session: session, panel: panel)
      else { throw Failure("Cannot reopen export chooser") }
      try await panel.waitUntilShown()
      if collision {
        try Data("already here".utf8).write(to: destination, options: .withoutOverwriting)
      }
      panel.finish(destination)
      await action.value
      if collision {
        guard model.alert != nil, model.copies[id] == nil, model.history.first?.text == history,
          try Data(contentsOf: destination) == Data("already here".utf8)
        else { throw Failure("Export replaced an existing file") }
        model.alert = nil
        try FileManager.default.removeItem(at: destination)
        continue
      }
      for _ in 0..<500 where model.copies[id] != nil {
        try await Task.sleep(for: .milliseconds(20))
      }
      guard model.alert == nil, model.copies[id] == nil, model.recoveryJobs[id] == nil,
        model.history.first?.text == L("Cópia verificada e salva · ")
          + destination.lastPathComponent,
        try Data(contentsOf: destination) == Data("server".utf8),
        try Data(contentsOf: local) == Data("changed locally".utf8)
      else { throw Failure("Invalid offline export: \(String(describing: model.alert))") }
    }
    print("PASS server export chooser, second click, cancel, name conflict and separate file")
  }

  @MainActor private func checkPanels(
    _ model: Manager, id: UUID, other: UUID, summary: Summary
  ) async throws {
    let origin = try MountedOrigin(model, id: id)
    let independent = try MountedOrigin(model, id: other)
    let panel = HeldFilePanel()
    let second = HeldFilePanel()
    let first = Task { try await model.chooseURL(panel, on: origin) }
    let concurrent = Task { try await model.chooseURL(second, on: independent) }
    defer {
      panel.finish(nil)
      second.finish(nil)
      first.cancel()
      concurrent.cancel()
    }
    try await panel.waitUntilShown()
    try await second.waitUntilShown()
    guard model.filePanels.count == 2,
      try await model.chooseURL(HeldFilePanel(), on: origin) == nil, panel.focuses == 1
    else { throw Failure("Duplicate file panel was not focused") }
    first.cancel()
    do {
      _ = try await first.value
      throw Failure("Ignored chooser cancellation")
    } catch is CancellationError {}
    guard panel.cancelled, model.filePanels[id] == nil, !second.cancelled else {
      throw Failure("Closed the wrong panel")
    }
    second.finish(independent.root)
    guard try await concurrent.value == independent.root, model.filePanels.isEmpty else {
      throw Failure("Independent panel lost its selection")
    }

    let stale = HeldFilePanel()
    let operation = Task { try await model.chooseURL(stale, on: origin) }
    defer {
      stale.finish(nil)
      operation.cancel()
    }
    try await stale.waitUntilShown()
    guard let retired = origin.bridge else { throw Failure("Missing original bridge") }
    // Simulate Finder winning between the last review and diskutil. Its
    // notification arrives while the manager still owns the eject phase.
    model.beforeEject = { [unowned model] target in
      guard target == id else { throw Failure("Wrong volume reserved") }
      if retired.isLocal {
        try await Mount.ejectImage(origin.root, owner: retired)
      } else {
        try await Mount.detach(origin.root, owner: retired)
      }
      await model.receivedUnmount(origin.root)
      try origin.requireMounted(model)
    }
    defer { model.beforeEject = nil }
    do {
      try await model.shortcutEject(id)
      throw Failure("Reported a duplicate eject as successful")
    } catch let error as Failure
      where error.message == L("O volume mudou. Confira as edições e tente ejetar novamente.")
    {}
    model.beforeEject = nil
    guard model.mounts[id] == nil, model.bridges[id] == nil, model.unconfirmed[id] == nil else {
      throw Failure("Kept a stale connection after an external eject")
    }
    print("PASS external eject just before command, no replay, connection released")
    guard stale.cancelled, try await operation.value == nil, model.filePanels.isEmpty else {
      throw Failure("Ejected volume left a dialog open")
    }
    let blocked = Mount.Unconfirmed(holding: retired)
    model.hold(blocked, for: id)
    model.mount(summary)
    guard model.unconfirmed[id] === blocked, model.mounts[id] == nil,
      model.automatic[id] == nil, model.working[id] != nil
    else { throw Failure("Restarted a mount with an unresolved outcome") }
    try independent.requireMounted(model)
    await model.recheckEjection(id)
    guard model.unconfirmed[id] == nil, model.working[id] == nil else {
      throw Failure("Confirmed ejection did not release the connection")
    }
    print("PASS unresolved mount blocked, other volume active, released by independent check")
    try await model.mountFromShortcut(summary)
    let replacement = try MountedOrigin(model, id: id)
    guard (try? origin.requireMounted(model)) == nil, replacement.root == origin.root,
      try await Mount.isMounted(replacement.root), try await Mount.isMounted(independent.root)
    else { throw Failure("Missing replacement disk") }
    await model.receivedUnmount(origin.root)
    try replacement.requireMounted(model)
    try independent.requireMounted(model)
    print(
      "PASS two independent file panels, duplicate focus, cancellation, eject and delayed notification"
    )
  }

  private enum DuringPathLookup: CaseIterable { case cancel, reset, remount }

  @MainActor func exerciseFileSelection(_ model: Manager, id: UUID, other: UUID) async throws {
    let path = "Leia-me.txt"
    let folder = "Exemplos"
    guard let item = model.profiles.first(where: { $0.id == id }), let outside = model.mounts[other]
    else { throw Failure("Missing volume") }
    try await checkPanels(model, id: id, other: other, summary: item)
    let origin = try MountedOrigin(model, id: id)
    let file = origin.root.appendingPathComponent(path, isDirectory: false)
    let directory = origin.root.appendingPathComponent(folder, isDirectory: true)
    let otherFile = outside.appendingPathComponent(path, isDirectory: false)
    for invalid in [origin.root, directory, otherFile] {
      if (try? await origin.selectedPath(invalid, in: model)) != nil {
        throw Failure("Accepted a directory or a file from a different mount")
      }
    }
    guard try await origin.selectedPath(file, in: model) == path else {
      throw Failure("Chooser changed the filename")
    }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let previous = "Unrelated clipboard contents"
    guard board.setString(previous, forType: .string) else { throw Failure("No test pasteboard") }
    let testLink = URL(string: "https://example.invalid/test")!

    for change in DuringPathLookup.allCases {
      let copy = try CopyOrigin(model, id: id)
      let current = copy.mount
      let selected = current.root.appendingPathComponent(path, isDirectory: false)
      let (started, notify) = AsyncStream<Void>.makeStream()
      let gate = DispatchSemaphore(value: 0)
      let attempt = Task {
        defer { notify.finish() }
        return try await FinderSelection.$inspecting.withValue({
          notify.yield()
          guard !Thread.isMainThread, gate.wait(timeout: .now() + 15) == .success else {
            throw Failure("Source lookup blocked the main actor or timed out")
          }
        }) { try await current.selectedPath(selected, in: model) }
      }
      defer {
        attempt.cancel()
        gate.signal()
      }
      var reached = false
      for await _ in started {
        reached = true
        break
      }
      guard reached, await model.shortcutStatus(other) == L("Montado"),
        try await MountedOrigin(model, id: other).selectedPath(otherFile, in: model) == path
      else { throw Failure("Independent path lookup blocked") }
      switch change {
      case .cancel: attempt.cancel()
      case .reset: copy.bridge.storage.resetSession()
      case .remount:
        try await model.shortcutEject(id)
        try await model.mountFromShortcut(item)
      }
      gate.signal()
      do {
        _ = try await attempt.value
        throw Failure("Accepted obsolete file selection")
      } catch is CancellationError where change == .cancel {
      } catch let error as Failure where change != .cancel && error.status == 412 {}
      if change != .cancel {
        do {
          try await model.publishLink(
            testLink, profile: copy.bridge.storage.profile,
            from: current, to: board)
          throw Failure("Published link for an obsolete mount")
        } catch let error as Failure where error.status == 412 {}
      }
      guard board.string(forType: .string) == previous else {
        throw Failure("Unexpected clipboard change")
      }
    }
    print(
      "PASS selectable files, other mount, stalled lookup, reset, cancel and same-profile remount")
  }
#endif
