#if DEBUG || MOUNTLY_BENCH
  import MountCore
  import SwiftUI

  /// Require a real PUT through the mounted filesystem. The panel
  /// supplies a disposable local name without prompting the user.
  @MainActor func exerciseInterruptedSave(
    _ model: Manager, ids: inout [UUID], folder: URL, template: Profile
  ) async throws {
    var p = template
    p.id = UUID()
    let id = p.id
    p.name = "WriteTest-" + String(id.uuidString.prefix(8))
    p.readOnly = false
    p.root = "Recovery-SFTP"
    p.protectFinderDeletes = true
    let fm = FileManager.default
    let pending = Journal.root.appending(component: id.uuidString)
    guard model.profiles.isEmpty, p.host == "127.0.0.1", p.kind == .sftp,
      p.hiddenInFinder == true, p.localDisk == false,
      Journal.root.standardizedFileURL.path
        == EditSession.root.appending(component: "TestPending").standardizedFileURL.path,
      !fm.fileExists(atPath: pending.path)
    else { throw Failure("Expected a new isolated test journal") }
    let local = folder.appending(component: "Source.bin")
    let target = folder.appending(component: "Recovered.bin")
    let name = "Interrupted.bin"
    var data = Data("fixture-interrupt-upload".utf8)
    let block = Data(UInt8.min...UInt8.max)
    for _ in 0..<12288 { data.append(block) }
    try data.write(to: local, options: .withoutOverwriting)
    ids.append(id)
    try model.save(Account(p, secret: "test-only"))
    model.mount(Summary(p))
    for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard !model.busy, let point = model.mounts[id], let bridge = model.bridges[id],
      !bridge.isLocal, !bridge.storage.profile.readOnly
    else { throw Failure("No writable test volume") }
    let blocked = UploadEvent(id: UUID(), path: name, stage: .openingBlocked)
    let message = L("Edição bloqueada durante a leitura · ") + name
    do {
      for _ in 0..<2 { model.changed(id, blocked) }
      guard model.history.first?.text == message,
        model.history.filter({ $0.text == message }).count == 1, model.issues[id] == nil,
        model.saveWarnings[id] == nil, model.transfers[id] == nil
      else { throw Failure("A preview lock looked like a failed save") }
      let result = try await RecoveryIO.perform(for: id) {
        do {
          try FileManager.default.copyItem(at: local, to: point.appending(component: name))
          return "returned"
        } catch {
          return "error \((error as NSError).code)"
        }
      }
      for _ in 0..<250 where model.saveWarnings[id]?.items.first?.recovery == nil {
        try await Task.sleep(for: .milliseconds(20))
      }
      model.refreshPending(id)
      await model.waitForPending()
      let prior = model.saveWarnings[id]?.items.first?.id
      model.changed(id, blocked)
      guard prior != nil, model.saveWarnings[id]?.items.first?.id == prior else {
        throw Failure("A preview lock displaced the interrupted upload")
      }
      // A delayed receipt with an unconfirmed Finder size must preserve
      // this interrupted write and its independent recovery action.
      let stale = UploadEvent(
        id: UUID(), path: name, stage: .confirmed, confirmedBytes: 1, needsFinderRefresh: true)
      let check = L("Confira o tamanho no Finder · ") + name
      for _ in 0..<2 { model.changed(id, stale) }
      guard let warnings = model.saveWarnings[id],
        warnings.items.map(\.operation) == [.visibility, .save],
        let visibility = warnings.items.first, visibility.recovery == nil,
        model.history.filter({ $0.text == check }).count == 1
      else { throw Failure("A stale Finder size was reported as a failed upload") }
      model.dismissSaveWarning(id, warning: visibility.id)
      guard model.saveWarnings[id]?.items.first?.id == prior else {
        throw Failure("Dismissing a size warning lost the interrupted upload")
      }
      let entries = try Journal.pending(id)
      print(
        "MENU SFTP upload", result, "pending", entries.count, "warnings",
        model.saveWarnings[id]?.items.count ?? 0)
      guard let warning = model.saveWarnings[id]?.items.first(where: { $0.path == name }),
        warning.recovery?.bytes == Int64(data.count), entries.count == 1,
        let entry = entries.first,
        entry.deletingLastPathComponent().standardizedFileURL.path
          == pending.standardizedFileURL.path,
        try Data(contentsOf: PendingUpload(folder: entry).file) == data
      else { throw Failure("Missing verified recovery action after SFTP outage") }
      try await model.ejectChecked(id, confirm: { _ in true })
      guard let names = try PendingUpload(folder: entry).locations, names.path == name,
        !names.temporary.contains("/"), names.temporary.hasPrefix("Mountly-upload-"),
        names.temporary.hasSuffix(".partial")
      else { throw Failure("Missing name of remote stage after eject") }
      try Data(names.temporary.utf8).write(
        to: folder.appending(component: "Stage.txt"), options: .withoutOverwriting)
      guard
        warning.issue.contains(
          L("O SFTP não confirmou o envio. O arquivo no servidor pode estar vazio ou incompleto."))
      else {
        throw Failure("Unclear warning after SFTP write interruption")
      }
      guard model.mounts[id] == nil, model.bridges[id] == nil, model.canReviewPending(id)
      else { throw Failure("No recovery after eject") }
      try capture(
        SaveWarningList(model: model, selected: id).padding(16).frame(width: 368),
        "interrupted-save")
      model.alert = nil
      let panel = HeldFilePanel()
      guard let export = model.exportWarning(warning.id, id: id, choosing: panel)
      else { throw Failure("No save action after eject") }
      try await panel.waitUntilShown()
      panel.finish(target)
      await export.value
      await model.waitForPending()
      guard model.alert == nil, try Data(contentsOf: target) == data,
        try Data(contentsOf: local) == data, try Journal.pending(id) == entries,
        try Data(contentsOf: PendingUpload(folder: entry).file) == data
      else { throw Failure("Lost or changed the edit during export") }
      model.dismissSaveWarning(id, warning: warning.id)
      guard try Journal.pending(id) == entries else { throw Failure("Dismiss removed the edit") }
      // After the warning is dismissed only the durable journal can
      // identify this empty destination. A matching leaf elsewhere and
      // the server's temporary file are not the destination.
      model.mount(Summary(p))
      for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      model.refreshPending(id)
      await model.waitForPending()
      guard !model.busy, let again = model.bridges[id], again !== bridge,
        model.pendingCount(id) == 1
      else { throw Failure("Missing pending save after remount") }
      let paths = [name, "Other/" + name, names.temporary]
      let marks = try await model.finderState(id, bridge: again, paths: paths)
      print("MENU SFTP pending after remount", marks)
      guard marks == [.pending, .none, .none] else {
        throw Failure("Wrong pending mark after remount")
      }
      try await model.ejectChecked(id, confirm: { _ in true })
      guard model.mounts[id] == nil, try Journal.pending(id) == entries,
        try Data(contentsOf: PendingUpload(folder: entry).file) == data
      else {
        throw Failure("Remount changed the pending upload")
      }
      // Remove only the verified, freshly minted test record.
      try fm.removeItem(at: entry)
      try model.remove(id)
      ids.removeLast()
      print(
        "PASS SFTP export from warning after eject, original, journal and recovered copy",
        data.count)
    } catch {
      if model.mounts[id] != nil {
        try? await model.ejectChecked(id, confirm: { _ in true })
      }
      if model.mounts[id] == nil, model.bridges[id] == nil {
        try? fm.removeItem(at: pending)
      }
      throw error
    }
  }
#endif
