#if DEBUG
  import Combine
  import MountCore
  import SwiftUI

  @MainActor private func previewSavedSelections(
    _ model: Manager, id: UUID, session: EditSession, paths: Set<String>,
    plan: EditSession.OfflinePlan
  ) async throws {
    let reference = try MountedOrigin(model, id: id)
    guard reference.bridge?.edits === session else { throw Failure("Mounted disk changed") }
    let saved = try await session.saveOfflineSelection(name: "Documentos do projeto", paths: paths)
    let single = try await session.saveOfflineSelection(
      name: "Conferência de planejamento antes da apresentação para a equipe",
      paths: ["Planejamento.txt"])
    let library = try await session.savedOfflineSelections()
    let exact = try await session.openOfflineSelection(saved)
    try reference.requireMounted(model)
    guard exact == paths, library.items.count == 2, library.unreadable == 0 else {
      throw Failure("Selection did not reopen")
    }
    try capture(
      OfflineSelectionLibrary(
        catalog: library, selectionCount: paths.count,
        name: .constant("Relatórios"), save: {}, choose: {}, use: { _ in }, remove: { _ in }
      )
      .padding(16).frame(width: 335), "offline-lists")
    try capture(
      OfflineSelectionRemoval(item: single, cancel: {}, remove: {}).padding(16).frame(width: 335),
      "offline-remove")
    try capture(
      OfflinePane(
        model: model, id: id, session: session, plan: plan, selection: exact, saved: saved,
        compare: {}
      )
      .padding(16).frame(width: 335), "offline-saved")
    try await session.removeOfflineSelection(single)
    try await session.removeOfflineSelection(saved)
    guard try await session.savedOfflineSelections().items.isEmpty else {
      throw Failure("Selection was not removed")
    }
    print("PASS offline saved selections and removal")
  }

  @MainActor private func exercisePreviousRecovery(
    _ model: Manager, id: UUID, point: URL, session: EditSession
  ) async throws {
    let path = "backup-drop.txt"
    let edited = Data("after transfer".utf8)
    try edited.write(to: point.appendingPathComponent(path), options: .atomic)
    guard let change = try await session.review(only: path).first else {
      throw Failure("Missing original for forced disconnect")
    }
    do {
      try await session.publish(change)
      throw Failure("Unexpected success after the SFTP disconnect")
    } catch let error as Failure where error.status == 502 {
      // The fixture closed its connection without acknowledging the rename.
    }
    model.refreshPending()
    await model.waitForPending()
    let entries = try Journal.pending(id)
    guard entries.count == 1, let folder = entries.first,
      let bridge = model.bridges[id],
      folder.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
        == EditSession.root.appendingPathComponent("TestPending").standardizedFileURL.path
    else { throw Failure("Missing isolated journal") }
    let record = try PendingUpload(folder: folder)
    guard record.canSavePrevious(using: bridge.storage.profile),
      record.path == path, record.state == "unconfirmed",
      try Data(contentsOf: record.file) == edited
    else { throw Failure("Invalid previous receipt after disconnect") }
    let count = await bridge.storage.statistics().requests
    try await DirectoryProbe.snapshot(model, bridge: bridge, name: "previous-version")
    guard await bridge.storage.statistics().requests == count else {
      throw Failure("Reading pending rows contacted the remote server")
    }
    let dest = EditSession.root.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dest) }
    let origin = try CopyOrigin(model, id: id)
    let approval = try await origin.approve(model, file: dest)
    model.startPreviousCopy(bridge.storage, record: record, dest: dest, approval: approval)
    guard model.copies[id] != nil else { throw Failure("No recovery progress") }
    for _ in 0..<300 where model.copies[id] != nil { try await Task.sleep(for: .milliseconds(50)) }
    guard model.copies[id] == nil, model.alert == nil,
      try Data(contentsOf: dest) == Data("before transfer".utf8),
      try PendingUpload(folder: folder) == record,
      try Data(contentsOf: record.file) == edited
    else { throw Failure("Previous version failed independent verification") }
    try await DirectoryProbe.checkAutomatic(model, bridge: bridge, id: id, folder: folder)
    guard try PendingUpload(folder: folder) == record, try Data(contentsOf: record.file) == edited
    else { throw Failure("Local edit lost after access was restored") }
    try FileManager.default.removeItem(at: folder)
    model.refreshPending()
    await model.waitForPending()
    print(
      "PASS previous version from a real pending SFTP upload, no network on disclosure, local edit unchanged"
    )
  }

  @MainActor func exerciseMountedProfiles(
    _ model: Manager, ids: inout [UUID], env: [String: String], values: String, hosts: String
  ) async throws {
    let ports = values.split(separator: ",").compactMap { Int($0) }
    let kinds: [Provider] = [.sftp, .ftp, .dav, .s3, .ftps, .implicitFTPS]
    guard ports.count == kinds.count else { throw Failure("Invalid fixture ports") }
    for (kind, port) in zip(kinds, ports) {
      var p = Profile()
      p.kind = kind
      p.name = "SyncUI-" + String(p.id.uuidString.prefix(8))
      p.host = "127.0.0.1"
      p.port = port
      p.known = hosts
      p.allowPlain = true
      p.root = "Panel-" + kind.rawValue
      if kind == .s3 {
        p.root = "prefix/" + p.root
        p.bucket = "mountly-test"
      }
      p.user = "fixture"
      p.readOnly = false
      if kind.usesFTP { p.exclusiveFTPWriter = true }
      if kind == .s3 {
        var network = p
        network.id = UUID()
        network.name = "Review-" + String(network.id.uuidString.prefix(8))
        network.root = "review-panel"
        if env["MOUNTLY_REVIEW_PROGRESS"] == "1" { network.bandwidth = 4096 }
        ids.append(network.id)
        try await exerciseReviewedS3(model, profile: network)
        ids.removeLast()
      }
      p.localEdits = true
      p.saveBattery = false
      p.autoUpload = true
      let id = p.id
      ids.append(id)
      let account = Account(p, secret: "test-only")
      let remote = try Storage(account)
      try model.save(account)
      // The OS has returned the point. Invalidate during publication
      // before the automatic uploader has been allowed to start.
      let boundary =
        kind == .s3
        ? model.$mounts.first { $0[id] != nil }.sink { [weak model] _ in
          model?.invalidateSessions()
        } : nil
      model.mount(Summary(p))
      for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      boundary?.cancel()
      let update = try await exerciseMountedAutomatic(
        model, id: id, kind: kind, remote: remote, env: env)
      try await exerciseEjectedOriginals(model, id: id)
      try FileManager.default.removeItem(at: EditSession.directory(id))
      try model.remove(id)
      try FileManager.default.removeItem(at: update)
      model.history.removeAll()
      print("PASS • automatic upload and bidirectional review", kind)
    }
  }

  // Keep the edit session and its exclusive lease out of the ejected test.
  @MainActor private func exerciseMountedAutomatic(
    _ model: Manager, id: UUID, kind: Provider, remote: Storage, env: [String: String]
  ) async throws -> URL {
    guard let point = model.mounts[id], let session = model.bridges[id]?.edits,
      let uploads = model.automatic[id], model.openingSessions.isEmpty,
      model.sessionEvents != nil
    else { throw Failure("Automatic connection unavailable \(kind) \(model.issues)") }
    if kind == .s3 {
      guard case .paused = model.automaticStatus[id],
        model.bridges[id]?.storage.sessionGeneration == 1, model.issues[id] != nil,
        model.reports[id] == nil
      else { throw Failure("Missing review after network change during mount") }
      try await exercisePreload(model, id: id, session: session)
      guard model.issues[id] == nil, model.mounts[id] == point else {
        throw Failure("Reconnect lost the attached disk")
      }
      uploads.start()
      print(
        "PASS session expired during mount, retained disk, paused upload, explicit reconnect"
      )
    }
    guard model.automaticStatus[id] == .watching(0) else {
      throw Failure("Automatic connection inactive \(kind) \(model.issues)")
    }
    try await session.prepareOffline(control: DownloadControl()) { _, _ in }
    try Data("from Finder".utf8).write(
      to: point.appendingPathComponent("Local.txt"), options: .atomic)
    for _ in 0..<150 {
      if model.history.first?.text == L("Envio automático") + " · Local.txt" && !model.busy {
        break
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    remote.refresh()
    guard try await remote.stat("Local.txt").size == 11 else { throw Failure("No upload") }
    uploads.pause()
    let previousDAV = kind == .dav ? try await remote.stat("Planejamento.txt") : nil
    let update = EditSession.root.appendingPathComponent("external-\(id)")
    try Data("server".utf8).write(to: update)
    for path in ["Planejamento.txt", "Relatório.txt", "Novo.txt"] {
      let old = path == "Novo.txt" ? nil : try await remote.stat(path)
      try await remote.apply(.put(update, old), to: path)
    }
    try Data("changed locally".utf8).write(
      to: point.appendingPathComponent("Relatório.txt"), options: .atomic)
    if let previousDAV, let storage = model.bridges[id]?.storage {
      let path = "Planejamento.txt"
      do {
        _ = try await storage.checkDAVLock(path, entry: previousDAV)
        throw Failure("DAV accepted a changed item as unlocked")
      } catch let error as Failure where error.status == 412 {
        guard
          error.message
            == L(
              "A versão do arquivo mudou. Confira a versão atual no servidor antes de consultar o bloqueio novamente."
            )
        else { throw error }
      }
      let entry = try await remote.stat(path)
      guard try await storage.checkDAVLock(path, entry: entry) == .clear else {
        throw Failure("DAV did not return a clear lock status")
      }
      for (state, name) in [
        (DAVLockState.clear, "clear"), (.locked, "locked"),
        (.unsupported, "unsupported"), (.incomplete, "incomplete"),
      ] {
        try capture(
          DAVLockSummary(state: state).padding(16).frame(width: 335),
          "dav-lock-" + name)
      }
    }
    if kind == .s3 {
      let wanted: Set<String> = ["Planejamento.txt", "Relatório.txt"]
      let selected = try await session.offlinePlan(selection: wanted)
      try capture(
        OfflinePane(model: model, id: id, session: session, compare: {})
          .padding(16).frame(width: 335), "offline-calculating")
      try capture(
        OfflinePane(
          model: model, id: id, session: session, plan: selected, selection: wanted,
          compare: {}
        ).padding(16).frame(width: 335), "offline-selection")
      try await previewSavedSelections(
        model, id: id, session: session, paths: wanted, plan: selected)
      let result = try await session.checkOfflineVersions(selection: wanted)
      guard selected.ready, result.folders == 1, result.counts[.changed] == 2,
        Set(result.rows.map(\.path)) == wanted,
        try Data(contentsOf: point.appendingPathComponent("Relatório.txt"))
          == Data("changed locally".utf8)
      else { throw Failure("Offline review widened the selection or changed the draft") }
      try capture(
        OfflineVersionResults(report: result, page: .constant(0), save: { _ in }).padding(
          16
        ).frame(width: 335),
        "offline-versions")
      guard
        let version = result.rows.first(where: { $0.path == "Relatório.txt" })?.serverCopy
      else { throw Failure("Missing server copy for an offline conflict") }
      try capture(
        OfflineServerOffer(server: version, choose: {}).padding(16).frame(width: 335),
        "offline-server-copy")
      guard let batch = result.batch, batch.count == 2 else {
        throw Failure("Missing difference batch")
      }
      try capture(
        OfflineBatchOffer(choice: OfflineBatchChoice(batch)) { _ in }.padding(16)
          .frame(width: 335), "offline-batch")
      try await checkOfflineBatchExport(
        model, id: id, session: session, batch: batch,
        local: point.appendingPathComponent(version.path))
      try await checkOfflineServerExport(
        model, id: id, session: session, version: version,
        local: point.appendingPathComponent(version.path))
      print(
        "PASS selected server changes, local draft untouched and unrelated name excluded")
    }
    try await exerciseListCheck(model, id: id, session: session, point: point, kind: kind)
    try Data("local only".utf8).write(to: point.appendingPathComponent("Anotações.txt"))
    if kind == .sftp, let marker = env["MOUNTLY_TEST_EXPIRY"] {
      // Local notifications only. This never sleeps the user's machine.
      let center = NSWorkspace.shared.notificationCenter
      center.post(name: NSWorkspace.willSleepNotification, object: nil)
      let flag = URL(fileURLWithPath: marker)
      try Data().write(to: flag)
      center.post(name: NSWorkspace.didWakeNotification, object: nil)
      await Task.yield()
      await model.reconnect(id)
      guard let issue = model.issues[id], !issue.contains("test-only"),
        !model.history.contains(where: { $0.text.contains("test-only") }),
        model.mounts[id] == point, model.reports[id] == nil,
        try Data(contentsOf: point.appendingPathComponent("Relatório.txt"))
          == Data("changed locally".utf8)
      else { throw Failure("Failed to preserve work during failed login") }
      try FileManager.default.removeItem(at: flag)
      print("PASS • sleep notifications and expired SFTP password")
    }
    // Invalidate connections as on an NWPath change, and recover
    // with comparison enabled on explicit reconnect.
    model.invalidateSessions()
    let preference = "compare-" + id.uuidString
    Manager.defaults.set(true, forKey: preference)
    defer { Manager.defaults.removeObject(forKey: preference) }
    await model.reconnect(id)
    for _ in 0..<100 where model.reports[id] == nil && !model.busy {
      try await Task.sleep(for: .milliseconds(20))
    }
    for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard model.issues[id] == nil, let report = model.reports[id], report.conflicts == 1,
      let conflict = report.entries.first(where: { $0.difference == .conflict })
    else { throw Failure("Missing conflict \(kind) \(String(describing:model.alert))") }
    try capture(
      ReviewEdits(model: model, id: id, session: session, page: 1).padding(16).frame(
        width: 368), "server")
    model.applyServer(id, item: conflict, action: .both)
    for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard
      try Data(contentsOf: point.appendingPathComponent(conflict.path))
        == Data("server".utf8),
      model.reports[id]?.conflicts == 0, model.alert == nil
    else {
      throw Failure("Conflict resolution failed \(kind) \(String(describing:model.alert))")
    }
    let backups = try await session.recoveryCopies()
    guard let prior = backups.first(where: { $0.path == conflict.path && $0.local }) else {
      throw Failure("Missing recovery entry")
    }
    let comparison = try await session.compareCopy(prior, with: update)
    guard !comparison.identical, comparison.backup.text == "changed locally",
      comparison.other.text == "server"
    else { throw Failure("Invalid recovery preview") }
    guard let bridge = model.bridges[id] else { throw Failure("Missing edit volume") }
    let traffic = bridge.storage.transportHealth.requests
    try capture(
      RecoveryCenter(model: model, bridge: bridge, back: {})
        .padding(16).frame(width: 368), "center-" + kind.rawValue)
    guard traffic == bridge.storage.transportHealth.requests else {
      throw Failure("Recovery center contacted server on open")
    }
    let history = try await session.recoveryPage()
    try capture(
      RecoveryList(model: model, session: session, id: id, back: {}, initial: history)
        .padding(16).frame(width: 368), "recovery")
    try capture(
      RecoverySheet(source: conflict.path, chosen: conflict.path, result: comparison),
      "comparison")
    print("PASS • recovery preview", kind)
    if kind == .sftp {
      try await exercisePreviousRecovery(model, id: id, point: point, session: session)
    }
    await model.eject(id)
    guard model.mounts[id] == nil else { throw Failure("Still mounted") }
    return update
  }
#endif
