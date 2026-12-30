#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor func exercisePreload(
    _ model: Manager, id: UUID, session: EditSession
  ) async throws {
    guard let bridge = model.bridges[id], bridge.edits === session,
      model.mountCheck(id) == .off
    else { throw Failure("Unexpected preload preference") }
    let paths: Set<String> = ["Planejamento.txt"]
    let other: Set<String> = ["Relatório.txt"]
    let item = try await session.saveOfflineSelection(name: "Planejamento", paths: paths)
    let second = try await session.saveOfflineSelection(name: "Relatório", paths: other)
    let choice = MountCheck.prepare(item.reference)
    let network = model.simulatedNetwork
    defer {
      model.setMountCheck(id, to: .off)
      model.simulatedNetwork = network
    }

    let before = await bridge.storage.statistics()
    let initial = try await session.offlinePlan(selection: paths)
    guard initial.count == 1, initial.bytes == 8 else { throw Failure("Unexpected original count") }
    model.setMountCheck(id, to: .incoming(item.reference))
    guard model.mountCheck(id) == .off else { throw Failure("Skipped incoming list consent") }
    model.setMountCheck(id, to: choice)
    guard model.mountCheck(id) == .off else { throw Failure("Skipped saved list consent") }
    model.setMountCheck(id, to: .saved(item.reference))
    model.setMountCheck(id, to: .prepare(second.reference))
    guard model.mountCheck(id) == .saved(item.reference) else {
      throw Failure("Consent carried across saved lists")
    }
    model.setMountCheck(id, to: choice)
    model.setMountCheck(id, to: .incoming(item.reference))
    guard model.mountCheck(id) == choice else { throw Failure("Preload changed to inbox") }
    model.simulatedNetwork = NetworkConditions(
      wireless: true, ethernet: false, standard: false, ssid: nil)
    model.checkAfterConnecting(id, bridge: bridge)
    await model.listCheckJobs[id]?.value
    guard case .skippedNetwork = model.listChecks[id],
      await bridge.storage.statistics().requests == before.requests
    else { throw Failure("Preload ran on a constrained network") }

    model.simulatedNetwork = NetworkConditions(
      wireless: true, ethernet: false, standard: true, ssid: nil)
    await model.reconnect(id)
    await model.listCheckJobs[id]?.value
    let after = await bridge.storage.statistics()
    if case .skippedBusy = model.listChecks[id],
      after.memoryPressure || after.powerSaving || ProcessInfo.processInfo.isLowPowerModeEnabled
    {
      print("PASS deferred automatic download for memory or power")
    } else {
      let plan = try await session.offlinePlan(selection: paths)
      guard case .finished(let checked, let summary) = model.listChecks[id],
        checked.reference == item.reference, summary.preparation == .prepared(files: 1, bytes: 8),
        plan.ready, plan.storedCount == 1, after.bytes - before.bytes == 8,
        try await session.offlinePlan(selection: other).count == 1,
        try await session.auditOffline(selection: paths, plan: plan).bytes == 8
      else {
        throw Failure("Incomplete or widened preload \(String(describing: model.listChecks[id]))")
      }
      try capture(
        OfflinePane(
          model: model, id: id, session: session, plan: plan, selection: paths,
          saved: item, compare: {}
        ).padding(16).frame(width: 335), "offline-prepared")
      await model.reconnect(id)
      await model.listCheckJobs[id]?.value
      guard case .finished(_, let again) = model.listChecks[id], again.preparation == .present,
        await bridge.storage.statistics().bytes == after.bytes
      else { throw Failure("Repeated download on reconnect") }
      print(
        "PASS saved-list preload S3 one original 8 bytes, unselected file absent, repeated GETs 0")
    }
    model.setMountCheck(id, to: .saved(item.reference))
    guard !model.mountCheck(id).downloads, model.listChecks[id] == nil else {
      throw Failure("Download consent still active")
    }
    try await session.removeOfflineSelection(item)
    try await session.removeOfflineSelection(second)
  }

  @MainActor func exerciseListCheck(
    _ model: Manager, id: UUID, session: EditSession, point: URL, kind: Provider
  ) async throws {
    guard let bridge = model.bridges[id], bridge.edits === session, model.mountCheck(id) == .off
    else {
      throw Failure("Unexpected mount for list check")
    }
    let before = await bridge.storage.statistics()
    let key = MountCheck.key(id)
    let network = model.simulatedNetwork
    defer {
      model.setMountCheck(id, to: .off)
      model.simulatedNetwork = network
    }
    let paths: Set<String> = ["Planejamento.txt", "Relatório.txt"]
    let item = try await session.saveOfflineSelection(name: "Documentos do projeto", paths: paths)
    let choice = MountCheck.saved(item.reference)

    // A corrupt preference or a missing list must never turn a narrow
    // comparison into a full review.
    Manager.defaults.set(Data([0, 1]), forKey: key)
    model.setMountCheck(id, to: .full)
    guard model.mountCheck(id) == .invalid else {
      throw Failure("Malformed list became a full review")
    }
    model.setMountCheck(id, to: .off)
    model.setMountCheck(id, to: .full)
    model.setMountCheck(id, to: choice)
    guard model.mountCheck(id) == .full else {
      throw Failure("Full preference changed unexpectedly")
    }
    model.setMountCheck(id, to: .off)
    model.setMountCheck(id, to: choice)
    model.setMountCheck(id, to: .full)
    guard model.mountCheck(id) == choice else { throw Failure("List preference widened") }

    model.simulatedNetwork = NetworkConditions(
      wireless: false, ethernet: true, standard: false, ssid: nil)
    model.checkAfterConnecting(id, bridge: bridge)
    await model.listCheckJobs[id]?.value
    guard case .skippedNetwork = model.listChecks[id] else {
      throw Failure("Constrained network ignored")
    }
    model.simulatedNetwork = NetworkConditions(
      wireless: false, ethernet: true, standard: true, ssid: nil)
    model.checkAfterConnecting(id, bridge: bridge)
    let cancelled = model.listCheckJobs[id]
    model.working[id] = "Checking"
    model.working[id] = nil
    await cancelled?.value
    guard cancelled?.isCancelled == true, case .skippedBusy = model.listChecks[id],
      model.listCheckJobs[id] == nil, model.reports[id] == nil,
      await bridge.storage.statistics().requests == before.requests
    else { throw Failure("Foreground work did not displace the automatic check") }

    await model.reconnect(id)
    await model.listCheckJobs[id]?.value
    let after = await bridge.storage.statistics()
    guard model.issues[id] == nil, model.reports[id] == nil,
      model.listCheckJobs[id] == nil, before.bytes == after.bytes, !after.streaming,
      try Data(contentsOf: point.appendingPathComponent("Relatório.txt"))
        == Data("changed locally".utf8)
    else {
      throw Failure(
        "Automatic check changed draft, transferred contents or requested a full review")
    }
    if case .skippedBusy = model.listChecks[id],
      after.memoryPressure || after.powerSaving || ProcessInfo.processInfo.isLowPowerModeEnabled
    {
      try await session.removeOfflineSelection(item)
      print("PASS deferred offline list for memory or power", kind.rawValue)
      return
    }
    guard case .finished(let checked, let summary) = model.listChecks[id],
      checked.reference == item.reference, ListCheckNotice.caption(summary) != nil,
      summary.folders == 1, summary.differences == 2, summary.uncertain == 0,
      summary.matching == 0
    else {
      throw Failure("Missing list summary \(kind) \(String(describing:model.listChecks[id]))")
    }
    guard ListCheckNotice.caption(differences: 0, uncertain: 0) == nil,
      ListCheckNotice.caption(differences: 1, uncertain: 0)?.hasSuffix(L("diferença")) == true,
      ListCheckNotice.caption(differences: 0, uncertain: 1)?.hasSuffix(L("versão incerta")) == true,
      ListCheckNotice.caption(differences: 2, uncertain: 12)?.hasSuffix(L("versões incertas"))
        == true
    else { throw Failure("Incorrect offline menu caption") }
    let opened = try await model.openCheckedList(checked.reference, id: id, session: session)
    guard opened.0.reference == item.reference, opened.1 == paths else {
      throw Failure("Shortcut opened the wrong list")
    }
    let plan = try await session.offlinePlan(selection: paths)
    let audit = try await session.auditOffline(selection: paths, plan: plan)
    guard audit.files == 2, audit.bytes == 16,
      try Data(contentsOf: point.appendingPathComponent("Relatório.txt"))
        == Data("changed locally".utf8),
      await bridge.storage.statistics().requests == after.requests
    else {
      throw Failure("Audit read the draft or used the network")
    }
    print("PASS audit of two originals without draft or network", kind.rawValue, audit.bytes)
    try await checkOriginalFolder(model, id: id, session: session, paths: paths, plan: plan)
    guard await bridge.storage.statistics().requests == after.requests,
      try Data(contentsOf: point.appendingPathComponent("Relatório.txt"))
        == Data("changed locally".utf8)
    else { throw Failure("Original export used the network or replaced a draft") }
    print(
      "PASS original folder, independent of local and remote edits, zero requests", kind.rawValue)
    if kind == .s3 {
      try capture(
        OfflineOriginalOffer(
          model: model, id: id, session: session, selection: paths,
          name: item.name, plan: plan, dismiss: {}
        ).padding(16).frame(width: 335),
        "offline-original-folder")
      try previewAudit(model, id: id, session: session, paths: paths, plan: plan)
      try await previewListShortcut(model, profile: Summary(bridge.storage.profile), item: checked)
      try capture(
        OfflinePane(
          model: model, id: id, session: session, plan: plan, selection: paths, saved: item,
          compare: {}
        ).padding(16).frame(width: 335), "offline-check-saved")
      try capture(
        ListCheckSection(model: model, id: id, session: session, current: nil) { _, _ in }.padding(
          16
        ).frame(width: 335), "offline-check")
    }
    if kind == .s3 {
      try await exerciseIncoming(
        model, id: id, session: session, point: point, item: item,
        bridge: bridge, paths: paths, plan: plan)
    }
    let checkedRequests = await bridge.storage.statistics().requests
    try await session.removeOfflineSelection(item)
    let replacement = try await session.saveOfflineSelection(
      name: item.name, paths: ["Planejamento.txt"])
    var rejected = false
    do {
      _ = try await model.openCheckedList(checked.reference, id: id, session: session)
    } catch is Failure { rejected = true }
    guard rejected, replacement.reference != checked.reference else {
      throw Failure("Shortcut silently accepted a different list")
    }
    try await session.removeOfflineSelection(replacement)
    model.checkAfterConnecting(id, bridge: bridge)
    await model.listCheckJobs[id]?.value
    guard case .incomplete = model.listChecks[id], model.reports[id] == nil,
      await bridge.storage.statistics().requests == checkedRequests
    else {
      throw Failure("Unavailable list made a remote request")
    }
    model.checkAfterConnecting(id, bridge: bridge)
    let stale = model.listCheckJobs[id]
    model.setMountCheck(id, to: .off)
    await stale?.value
    guard stale?.isCancelled == true, model.listChecks[id] == nil, model.listCheckJobs[id] == nil
    else { throw Failure("Disabled check republished stale results") }
    print(
      "PASS automatic list on reconnect", kind.rawValue, "changed", summary.differences, "folders",
      summary.folders, "requests including reconnect", after.requests - before.requests,
      "content bytes", after.bytes - before.bytes)
  }

  @MainActor private func exerciseIncoming(
    _ model: Manager, id: UUID, session: EditSession, point: URL, item: SavedOfflineSelection,
    bridge: Bridge, paths: Set<String>, plan: EditSession.OfflinePlan
  ) async throws {
    guard let profile = model.profiles.first(where: { $0.id == id }) else {
      throw Failure("Missing incoming profile")
    }
    let start = await bridge.storage.statistics()
    let consent = MountCheck.incoming(item.reference)
    model.setMountCheck(id, to: consent)
    guard model.mountCheck(id) == consent, consent.download == .incoming,
      await bridge.storage.statistics().requests == start.requests
    else {
      throw Failure("Saving the incoming preference used the network")
    }
    model.checkAfterConnecting(id, bridge: bridge)
    await model.listCheckJobs[id]?.value
    guard case .finished(_, let result) = model.listChecks[id],
      result.preparation == .received(files: 2, bytes: 12),
      model.listChecks[id]?.hasIncoming == true,
      let box = try await model.readIncoming(profile), Set(box.paths) == paths,
      await bridge.storage.statistics().bytes == start.bytes + 24,
      try Data(contentsOf: point.appendingPathComponent("Relatório.txt"))
        == Data("changed locally".utf8)
    else { throw Failure("Unexpected incoming versions on S3") }
    try capture(
      ListCheckSection(model: model, id: id, session: session, current: item) { _, _ in }
        .padding(16).frame(width: 335), "incoming-setting")
    try capture(
      OfflineInboxView(model: model, summary: profile, initial: box, back: {}).frame(width: 368),
      "incoming-versions")
    model.checkAfterConnecting(id, bridge: bridge)
    await model.listCheckJobs[id]?.value
    guard case .finished(_, let blocked) = model.listChecks[id],
      blocked.preparation == .waitingForReview,
      await bridge.storage.statistics().bytes == start.bytes + 24,
      try await session.auditOffline(selection: paths, plan: plan).bytes == 16
    else { throw Failure("Incoming policy repeated GETs or replaced the originals") }
    model.setMountCheck(id, to: .saved(item.reference))
    print("PASS S3 incoming UI, two versions, four GETs, no duplicate, drafts and originals intact")
  }

  @MainActor private func previewListShortcut(
    _ model: Manager, profile: Summary, item: SavedOfflineSelection
  ) async throws {
    guard ProcessInfo.processInfo.environment["MOUNTLY_RENDER"] != nil else { return }
    try capture(Panel(model: model).row(profile).padding(8).frame(width: 368), "offline-menu")
    let host = NSHostingView(
      rootView: VolumeDetails(model: model, summary: profile, list: item.reference, back: {})
        .fixedSize(horizontal: false, vertical: true).background(
          Color(nsColor: .windowBackgroundColor)))
    let window = NSPanel(
      contentRect: NSRect(origin: .zero, size: host.fittingSize),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    // Render the live view, including the asynchronous saved-list open and
    // estimate, without ordering the window in or taking focus from the user.
    for _ in 0..<35 {
      try await Task.sleep(for: .milliseconds(20))
      let size = host.fittingSize
      window.setContentSize(size)
      host.layoutSubtreeIfNeeded()
      if size.height > 350 { break }
    }
    try savePreview(host, name: "offline-shortcut")
  }

  @MainActor private func checkOriginalFolder(
    _ model: Manager, id: UUID, session: EditSession, paths: Set<String>,
    plan: EditSession.OfflinePlan
  ) async throws {
    let manager = FileManager.default
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let output = root.appending(path: "Offline")
    let panel = HeldFilePanel()
    guard
      let chooser = model.saveOfflineOriginals(
        paths, plan: plan, id: id, session: session, panel: panel)
    else { throw Failure("Original folder chooser unavailable") }
    try await panel.waitUntilShown()
    guard
      model.saveOfflineOriginals(
        nil, plan: plan, id: id, session: session, panel: HeldFilePanel()) == nil,
      panel.focuses == 1
    else { throw Failure("Another chooser widened the original selection") }
    panel.finish(output)
    await chooser.value
    for _ in 0..<500 where model.copies[id] != nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard model.copies[id] == nil, model.alert == nil,
      try manager.contentsOfDirectory(atPath: root.path) == ["Offline"],
      try Set(manager.contentsOfDirectory(atPath: output.path)) == paths
    else { throw Failure("Original folder missing: \(model.alert ?? "unexpected items")") }
    for path in paths {
      guard try Data(contentsOf: output.appending(path: path)) == Data("original".utf8)
      else { throw Failure("Saved a different revision instead of the initial original") }
    }
  }

  @MainActor private func previewAudit(
    _ model: Manager, id: UUID, session: EditSession, paths: Set<String>,
    plan: EditSession.OfflinePlan
  ) throws {
    let description =
      L("Não foi possível confirmar o original local e seus blocos. Preserve a pasta de edição.")
      + "\nRelatório.txt"
    let samples: [(String, OfflineAuditPane.Result?)] = [
      ("audit", nil), ("audit-ok", .verified(Date())), ("audit-issue", .problem(description)),
    ]
    for (name, result) in samples {
      try capture(
        OfflineAuditPane(
          model: model, id: id, session: session, selection: paths, plan: plan, dismiss: {},
          result: result
        )
        .padding(16).frame(width: 335), "offline-" + name)
    }
  }
#endif
