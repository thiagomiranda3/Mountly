#if DEBUG
  import BadgeKit
  import MountCore
  import SwiftUI

  @MainActor private func exerciseProgress(
    _ model: Manager, _ id: UUID, _ point: URL, _ session: EditSession
  ) async throws {
    let size: Int64 = 2 << 20
    let path = "Progress.bin"
    try Data(repeating: 74, count: Int(size)).write(to: point.appendingPathComponent(path))
    let changes = try await session.review(only: path)
    guard changes.count == 1 else { throw Failure("Missing progress input") }
    let task = Task { await model.publish(session, id: id, changes: changes) }
    var last: Int64 = 0
    var captured = false
    var waiting = false
    var invalid = false
    for _ in 0..<600 {
      try await Task.sleep(for: .milliseconds(40))
      guard let job = model.uploads[id]?.values.first else { break }
      if job.done < last || job.path != path || job.total != size || job.done > size {
        invalid = true
      }
      last = job.done
      if job.done == size && job.status == L("Aguardando confirmação…") { waiting = true }
      if !captured, job.done > 0, job.done < size,
        job.rate.estimate(remaining: size - job.done) != nil
      {
        try capture(UploadDetails(job: job).padding().frame(width: 330), "progress")
        // Combine the live upload with a deterministic local copy sample.
        var copy = CopyJob(id: id, path: "Local.bin", control: DownloadControl())
        copy.done = 1024 * 512
        copy.total = size
        copy.rate.observe(0, at: .now - .seconds(1))
        copy.rate.observe(copy.done)
        let aggregate = VolumeTransferSummary(copy: copy, uploads: [UUID(): job])
        guard aggregate.progress.count == 2,
          aggregate.progress.bytesPerSecond > (job.rate.bytesPerSecond ?? 0),
          aggregate.progress.remaining != nil
        else { throw Failure("Missing combined progress") }
        try capture(
          VStack(alignment: .leading, spacing: 12) {
            aggregate
            CopyProgress(model: model, job: copy)
            UploadDetails(job: job)
          }.padding().frame(width: 330), "volume-progress")
        let resuming = CopyJob(
          id: id, path: "Report.pdf", control: DownloadControl(), done: copy.done, total: size,
          phase: .checkingPrefix(checked: copy.done / 3, saved: copy.done))
        let queued = CopyJob(
          id: id, path: "Photos.zip", control: DownloadControl(), total: size,
          phase: .waitingForReader)
        try capture(
          VStack(alignment: .leading, spacing: 12) {
            CopyProgress(model: model, job: resuming)
            Divider()
            CopyProgress(model: model, job: queued)
          }.padding().frame(width: 330), "copy-resume-progress")
        captured = true
      }
    }
    let sent = await task.value
    await Task.yield()
    guard !invalid, captured, waiting, sent == [path], model.transfers[id] == nil,
      model.uploads[id]?.isEmpty == true
    else {
      throw Failure(
        "Progress invalid=\(invalid) sample=\(captured) waiting=\(waiting) done=\(last) sent=\(sent)"
      )
    }
    print("PASS 2 MiB disk upload, monotone progress, speed, ETA, verification and cleanup")
  }

  @MainActor private func exerciseEditorSignal(
    _ model: Manager, _ id: UUID, _ point: URL, _ session: EditSession, trigger: String
  ) async throws {
    guard let uploads = model.automatic[id], let storage = model.bridges[id]?.storage,
      model.automaticStatus[id] == .watching(0)
    else { throw Failure("No automatic observer") }
    let name = "Document.docx"
    let file = point.appendingPathComponent(name)
    guard try Data(contentsOf: file) == Data("original".utf8) else {
      throw Failure("Wrong document")
    }
    // Another client starts editing only after the disk has been prepared.
    let ready = URL(fileURLWithPath: trigger)
    try Data().write(to: ready, options: .withoutOverwriting)
    for _ in 0..<100 where FileManager.default.fileExists(atPath: trigger) {
      try await Task.sleep(for: .milliseconds(50))
    }
    guard !FileManager.default.fileExists(atPath: trigger) else { throw Failure("No marker") }
    let edit = Data("my edit!".utf8)
    try edit.write(to: file, options: .atomic)
    for _ in 0..<180 {
      if case .paused = model.automaticStatus[id], !model.busy { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    model.refreshPending(id)
    await model.waitForPending()
    let page = try await PendingPage.load(id: id, profile: storage.profile, index: 0)
    guard case .paused(let reason) = model.automaticStatus[id],
      reason?.contains(name) == true, model.pending[id] == 1, page.total == 1,
      let row = page.rows.first, row.canSend, let record = row.record,
      record.possibleEdit, record.path == name, try Data(contentsOf: record.file) == edit,
      try Data(contentsOf: file) == edit, session.drafts.paths[name] != nil
    else { throw Failure("The editing warning or pending copy is missing") }
    try capture(
      AutomaticControls(model: model, id: id).padding().frame(width: 368), "editor-warning")
    uploads.start()
    guard case .paused = model.automaticStatus[id] else { throw Failure("Unreviewed retry") }
    let copy = try await record.recover(using: storage, approved: storage.currentSession)
    guard copy != name, try Data(contentsOf: record.file) == edit else {
      throw Failure("Recovery changed the pending document")
    }
    // Only this private smoke profile is disposable.
    try await model.ejectChecked(id, confirm: { _ in true })
    guard model.mounts[id] == nil,
      record.id.deletingLastPathComponent().lastPathComponent == id.uuidString,
      try PendingUpload(folder: record.id) == record
    else { throw Failure("Recovery changed during ejection") }
    try FileManager.default.removeItem(at: record.id)
    try FileManager.default.removeItem(at: EditSession.directory(id))
    try model.remove(id)
    print(
      "PASS paused at editor marker, sealed journal, no replay, explicit recovery under new name")
  }

  @MainActor private func exerciseAutomatic(
    _ model: Manager, _ id: UUID, _ point: URL, _ session: EditSession
  ) async throws {
    guard let uploads = model.automatic[id], model.automaticStatus[id] == .watching(0) else {
      throw Failure("Observer did not start")
    }
    func save(_ name: String, _ value: String) throws {
      try Data(value.utf8).write(to: point.appendingPathComponent(name), options: .atomic)
    }
    let obsolete = AdmissionPause(uploads, path: "Draft.txt")
    defer { obsolete.release() }
    try save("Draft.txt", "Stay here")
    try await EjectionProbe.justSaved(model, id: id)
    for _ in 0..<30 where model.automaticStatus[id] == .watching(0) {
      try await Task.sleep(for: .milliseconds(100))
    }
    guard model.automaticStatus[id] == .watching(1) else {
      throw Failure("Expected queued draft")
    }
    guard let bridge = model.bridges[id] else { throw Failure("No edit bridge") }
    let draft = try await FinderSelection.batch(
      [point.appendingPathComponent("Draft.txt")],
      root: point, bridge: bridge)
    let label = try await model.finderSummary(draft)
    guard draft.actions.isEmpty, label == L(FinderMark.pending.title)
    else { throw Failure("New draft exposed a remote action or missed pending status") }
    print("PASS Finder pending edit has only local state")
    let previousReview = session.drafts.review
    guard let initial = previousReview.paths["Draft.txt"] else {
      throw Failure("Missing first draft event")
    }
    try await EjectionProbe.whileConfirming(model, id: id)
    try await EjectionProbe.changeDraft(model, id: id, session: session, initial: initial) {
      try save("Draft.txt", "Updated during ejection")
    }
    guard let final = session.drafts.paths["Draft.txt"], final != initial,
      model.automaticStatus[id] == .watching(1)
    else { throw Failure("An unsuccessful eject lost an edit") }
    guard try await !session.drafts.markReviewed(previousReview),
      session.drafts.review.paths["Draft.txt"] == final,
      try await model.finderSummary(draft) == L(FinderMark.pending.title)
    else { throw Failure("Stale review dismissed a later edit in Finder") }
    print("PASS changed draft retained across refused ejection")
    print("PASS obsolete acknowledgement kept the latest draft and Finder state")
    let initialRequests = await bridge.storage.statistics().requests
    try await obsolete.wait()
    guard model.working[id] == nil, model.transfers[id] == nil else {
      throw Failure("Checking a pending journal occupied the volume")
    }
    try await EjectionProbe.reset(model, id: id)
    guard case .paused = model.automaticStatus[id], session.drafts.paths["Draft.txt"] != nil
    else {
      throw Failure("Session invalidation lost queued draft")
    }
    try save("Paused.txt", "paused")
    try await Task.sleep(for: .milliseconds(500))
    uploads.start()
    let replaced = AdmissionPause(uploads, path: "Hello.txt")
    defer { replaced.release() }
    try save(".hidden", "hidden")
    try save("temporary.tmp", "temp")
    try save("empty.txt", "")
    try save("Transient.txt", "deleted")
    try FileManager.default.removeItem(at: point.appendingPathComponent("Transient.txt"))
    try save("Hello.txt", "first")
    try await Task.sleep(for: .milliseconds(700))
    try save("Hello.txt", "second")
    try await obsolete.finish()
    try await replaced.wait()
    guard let earlier = session.drafts.paths["Hello.txt"],
      model.working[id] == nil, model.transfers[id] == nil,
      await bridge.storage.statistics().requests == initialRequests
    else { throw Failure("An obsolete preflight reached the server") }
    try save("Hello.txt", "last version")
    for _ in 0..<60 where session.drafts.paths["Hello.txt"] == earlier {
      try await Task.sleep(for: .milliseconds(100))
    }
    guard let latest = session.drafts.paths["Hello.txt"], latest != earlier else {
      throw Failure("Did not receive a newer edit during preflight")
    }
    try await replaced.finish()
    guard session.drafts.paths["Hello.txt"] == latest else {
      throw Failure("Old preflight consumed the replacement event")
    }
    let foreground = AdmissionPause(uploads, path: "New.txt")
    defer { foreground.release() }
    try save("New.txt", "new file")
    model.working[id] = "Testing foreground operation"
    try await Task.sleep(for: .seconds(4))
    guard model.history.filter({ $0.text.hasPrefix(L("Envio automático") + " · ") }).isEmpty
    else { throw Failure("Overlapped foreground work") }
    model.working[id] = nil
    try await foreground.wait()
    model.working[id] = "Foreground during preflight"
    try await foreground.finish()
    guard model.working[id] == "Foreground during preflight",
      session.drafts.paths["New.txt"] != nil, model.transfers[id] == nil
    else { throw Failure("Pending check overtook foreground work") }
    uploads.afterPendingCheck = nil
    model.working[id] = nil
    print(
      "PASS held preflight kept the volume responsive across session reset, new save and foreground work"
    )
    for _ in 0..<120 {
      if model.automaticStatus[id] == .watching(0) && !model.busy { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let sent = model.history.filter { $0.text.hasPrefix(L("Envio automático") + " · ") }
    guard sent.count == 2, model.automaticStatus[id] == .watching(0),
      try await session.automaticChange("Hello.txt") == nil
    else {
      throw Failure(
        "Unexpected automatic results: \(sent), \(String(describing: model.automaticStatus[id]))")
    }
    try capture(AutomaticControls(model: model, id: id).padding().frame(width: 368), "automatic")
    let imported = (0..<40).map { "Batch-\($0).txt" }
    for path in imported { try save(path, "legitimate import") }
    for _ in 0..<60 {
      if case .paused = model.automaticStatus[id] { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    guard case .paused = model.automaticStatus[id], session.drafts.massChanges,
      session.drafts.paths.keys.contains(where: { $0.hasPrefix("Batch-") })
    else { throw Failure("Bulk import did not pause automatic uploads") }
    uploads.start()
    guard case .paused = model.automaticStatus[id] else {
      throw Failure("Bulk import resumed without review")
    }
    for path in imported {
      let url = point.appendingPathComponent(path)
      guard try Data(contentsOf: url) == Data("legitimate import".utf8) else {
        throw Failure("Bulk import changed")
      }
      try FileManager.default.removeItem(at: url)
    }
    guard try await session.drafts.markReviewed(session.drafts.review),
      !session.drafts.review.needsReview, session.drafts.review.paths.isEmpty
    else { throw Failure("Couldn't acknowledge the mass change") }
    print("PASS • mass change pause, review, preserved local imports")
    uploads.pause()
    for name in ["Paused.txt", ".hidden", "temporary.tmp", "empty.txt", "New.txt"] {
      try FileManager.default.removeItem(at: point.appendingPathComponent(name))
    }
    print(
      "PASS • coalescing, foreground work, pause, new file, replacement, temp and deletion filters"
    )
  }

  @MainActor private func exerciseDiskConversion(
    _ model: Manager, id: UUID, report: (String) -> Void
  ) async throws {
    guard let profile = model.profiles.first(where: { $0.id == id }), model.mounts[id] == nil
    else { throw Failure("Missing closed workspace") }
    func waitForMenu() async throws {
      var last: String?
      for _ in 0..<600 where model.busy {
        if let step = model.working[id], step != last {
          report(step)
          last = step
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      guard !model.busy, model.profiles.contains(profile) else {
        throw Failure("Conversion did not settle or changed configuration")
      }
    }
    var prompts = 0
    model.checkDiskFormat(profile) { dialog in
      if dialog.messageText.contains(profile.name), dialog.messageText.contains("HFSX"),
        dialog.buttons.map(\.title) == [L("Cancelar"), L("Converter")],
        dialog.informativeText.contains("65 GiB")
      {
        prompts += 1
      }
      return .alertFirstButtonReturn
    }
    try await waitForMenu()
    guard prompts == 1, try await DiskExpansion.format(id) == .exfat,
      !FileManager.default.fileExists(atPath: DiskExpansion.archive(id).path)
    else { throw Failure("Cancel must keep the previous edit disk") }
    model.checkDiskFormat(profile) { _ in
      prompts += 1
      return .alertSecondButtonReturn
    }
    try await waitForMenu()
    guard prompts == 2, try await DiskExpansion.format(id) == .hfs,
      model.alert?.contains("HFSX") == true
    else { throw Failure("Conversion failed: \(model.alert ?? "-")") }
    model.alert = nil
    model.checkDiskFormat(profile) { _ in
      prompts += 1
      return .alertFirstButtonReturn
    }
    try await waitForMenu()
    guard prompts == 2, model.alert == L("Este disco já usa HFSX. Não há nada para converter.")
    else { throw Failure("Unexpected repeated conversion") }
    model.alert = nil
    print("PASS menu conversion cancelled, confirmed once, no second prompt or profile change")
  }

  @MainActor func exerciseEditableDisk(
    _ model: Manager, ids: inout [UUID], env: [String: String], port: Int, known: String
  ) async throws {
    var p = Profile()
    p.name = "Edit " + String(p.id.uuidString.prefix(6))
    p.host = "127.0.0.1"
    p.port = port
    p.known = known
    p.user = "fixture"
    p.readOnly = false
    p.localEdits = true
    p.hideLocalDisk = true
    let automatic = env["MOUNTLY_AUTO_SMOKE"] == "1" || env["MOUNTLY_EDITOR_SMOKE"] == "1"
    let testProgress = env["MOUNTLY_PROGRESS_TEST"] == "1" && !automatic
    if testProgress { p.bandwidth = 768 }
    p.autoUpload = automatic
    p.keepDrafts = env["MOUNTLY_DRAFT_HISTORY_TEST"] == "1"
    p.recordActivity = p.historyOnly
    ids.append(p.id)
    let account = Account(p, secret: "fixture-only")
    try model.save(account)
    let upgrade = env["MOUNTLY_LEGACY_EDIT_SMOKE"] == "1"
    let started = ContinuousClock.now
    func report(_ stage: String) {
      guard upgrade else { return }
      let line = "FORMAT \(started.duration(to: .now)) \(stage)\n"
      try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
    }
    report("prepare")
    if upgrade {
      try await EditSession.seedLegacyFixture(
        Storage(account), base: EditSession.root, journals: Journal.root)
    }
    report("mount")
    model.mount(Summary(p))
    for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    do {
      guard let point = model.mounts[p.id], let session = model.bridges[p.id]?.edits else {
        throw Failure("Editable mount failed: \(model.issues)")
      }
      guard let serviceBridge = model.bridges[p.id] else {
        throw Failure("Missing service volume")
      }
      guard serviceBridge.legacyEditingDisk == upgrade else { throw Failure("Wrong disk format") }
      if upgrade {
        report("mounted")
        try capture(Panel(model: model).row(Summary(p)).padding(12).frame(width: 368), "legacy-row")
      }
      let serviceSelection = try await FinderSelection.resolve(
        point.appendingPathComponent("Hello.txt"), root: point, bridge: serviceBridge)
      guard serviceSelection.actions == [.prepare, .inspect] else {
        throw Failure("Invalid service actions for an edit disk")
      }
      let batch = try await FinderSelection.batch(
        ["Hello.txt", "Untouched.bin"].map { point.appendingPathComponent($0) },
        root: point, bridge: serviceBridge)
      guard batch.actions == [.prepare], batch.paths.count == 2,
        try await session.offlinePlan(selection: batch.paths).ready
      else { throw Failure("Invalid offline selection") }
      print("PASS Finder multiple edits prepare only")
      if env["MOUNTLY_PROGRESS_TEST"] == "1" {
        let versions = try await session.checkOfflineVersions(selection: batch.paths)
        guard versions.counts[.uncertain] == 2, versions.matching == 0 else {
          throw Failure("SFTP dates and sizes incorrectly confirmed contents")
        }
        try capture(
          OfflineVersionResults(report: versions, page: .constant(0), save: { _ in }).padding(
            16
          ).frame(width: 335),
          "offline-uncertain")
        try capture(
          OfflineContentOffer(report: versions, confirm: {}).padding(16).frame(width: 335),
          "offline-content-estimate")
        let contents = try await session.checkOfflineContents(
          selection: batch.paths, estimate: versions.estimatedBytes)
        guard contents.matching == 2, contents.compared == 2, contents.rows.isEmpty else {
          throw Failure("SFTP reference bytes were not independently confirmed")
        }
        try capture(
          OfflineVersionResults(report: contents, page: .constant(0), save: { _ in }).padding(
            16
          ).frame(width: 335),
          "offline-content-result")
        print("PASS selected SFTP contents, reader with a configured bandwidth limit")
      }
      let initialPlan = try await session.offlinePlan()
      guard initialPlan.ready else { throw Failure("Missing items in offline plan") }
      try capture(
        OfflinePane(model: model, id: p.id, session: session, plan: initialPlan, compare: {})
          .padding(16).frame(width: 368), "offline")
      if let disk = model.bridges[p.id] {
        try capture(
          OfflinePicker(bridge: disk, selected: [], cancel: {}, apply: { _ in })
            .padding(16).frame(width: 368), "offline-picker")
      }
      model.prepareOffline(session, id: p.id)
      for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      guard try await session.offlinePlan().ready else { throw Failure("Preparation failed") }
      if env["MOUNTLY_EDITOR_SMOKE"] == "1", let trigger = env["MOUNTLY_EDITOR_TRIGGER"] {
        try await exerciseEditorSignal(model, p.id, point, session, trigger: trigger)
        exit(0)
      }
      if p.historyOnly { model.automatic[p.id]?.pause() }
      if testProgress { try await exerciseProgress(model, p.id, point, session) }
      if automatic {
        try await exerciseAutomatic(model, p.id, point, session)
      }
      try Data("updated locally".utf8).write(
        to: point.appendingPathComponent("Hello.txt"), options: .atomic)
      try Data("Draft".utf8).write(to: point.appendingPathComponent("Draft.txt"))
      let changes = try await session.review()
      guard changes.count == 2 else { throw Failure("Unexpected changes") }
      try capture(
        ReviewEdits(model: model, id: p.id, session: session, changes: changes).padding(16)
          .frame(width: 368), "review")
      let sent: [String]
      if model.canCheckOriginal(p.id) {
        let input = Data("updated locally".utf8)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(
          UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source) }
        try input.write(to: source, options: .withoutOverwriting)
        let selected = try await session.bindForReview(
          changes.filter { !$0.isNew }, against: .file(source))
        try capture(
          ReviewEdits(
            model: model, id: p.id, session: session, changes: changes,
            selection: ["Hello.txt"], reference: .checksum, checksum: "e3b0c442"
          ).padding(16)
            .frame(width: 368), "review-sha256")
        try capture(
          ReviewEdits(
            model: model, id: p.id, session: session, changes: changes,
            selection: ["Hello.txt", "Draft.txt"], reference: .manifest
          ).padding(16)
            .frame(width: 368), "review-manifest")
        sent = await model.publish(
          session, id: p.id, changes: selected, checkedOriginal: true)
        print("PASS reviewed original before upload")
      } else {
        sent = await model.publish(session, id: p.id, changes: changes.filter { !$0.isNew })
      }
      guard sent == ["Hello.txt"], try await session.review().map(\.path) == ["Draft.txt"]
      else { throw Failure("Selection failed") }
      report("eject")
      await model.eject(p.id)
      guard model.mounts[p.id] == nil else { throw Failure("Ejection failed") }
      report("detached")
    }
    guard let signal = env["MOUNTLY_STOP_TEST_SERVER"] else {
      throw Failure("Missing test harness")
    }
    let flag = URL(fileURLWithPath: signal)
    try Data().write(to: flag)
    for _ in 0..<100 where FileManager.default.fileExists(atPath: signal) {
      try await Task.sleep(for: .milliseconds(50))
    }
    guard !FileManager.default.fileExists(atPath: signal) else {
      throw Failure("Server still active")
    }
    report("server stopped")
    if upgrade { try await exerciseDiskConversion(model, id: p.id, report: report) }
    report("mount")
    model.mount(Summary(p))
    for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard let reopened = model.mounts[p.id], let disk = model.bridges[p.id],
      !disk.legacyEditingDisk,
      try Data(contentsOf: reopened.appendingPathComponent("Untouched.bin"))
        == Data(repeating: 42, count: 1 << 20),
      try await disk.edits?.review(compareContent: true).map(\.path) == ["Draft.txt"],
      await disk.storage.statistics().requests == 0
    else { throw Failure("Disconnected disk unavailable") }
    report("remounted")
    guard let editSession = disk.edits else { throw Failure("Missing edit disk") }
    let textFilter = SearchFilter(.files, fileExtension: "txt")
    let page = try await editSession.searchDisk("", filter: textFilter)
    guard Set(page.rows.map(\.path)) == Set(["Hello.txt", "Draft.txt"]),
      let draft = page.rows.first(where: { $0.name == "Draft.txt" }),
      try await editSession.localURL(for: draft).path
        == reopened.appendingPathComponent("Draft.txt").path,
      await disk.storage.statistics().requests == 0
    else { throw Failure("Offline edit search returned stale names or accessed SFTP") }
    for width: CGFloat in [335, 368] {
      try capture(
        EditSearchView(
          model: model, id: p.id, session: editSession, request: .init(filter: textFilter),
          page: page
        ).padding(16).frame(width: width), width == 335 ? "edit-search-compact" : "edit-search")
    }
    print("PASS offline SFTP search and local draft selection without requests")
    if p.historyOnly {
      guard let session = disk.edits, let monitor = model.automatic[p.id],
        monitor.historyOnly, model.automaticStatus[p.id] == .watching(0)
      else { throw Failure("No offline history observer") }
      let initial = "Untouched.bin"
      let backup = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: backup) }
      try FileManager.default.removeItem(at: reopened.appendingPathComponent(initial))
      guard try await session.originalNames(matching: "untouched") == [initial] else {
        throw Failure("Missing initial index")
      }
      try await session.exportOriginal(initial, to: backup)
      do {
        try await session.exportOriginal("Hello.txt", to: backup)
        throw Failure("Original export replaced an existing file")
      } catch is Failure {
        guard try Data(contentsOf: backup) == Data(repeating: 42, count: 1 << 20) else {
          throw Failure("Incorrect original bytes")
        }
      }
      print("PASS deleted initial original exported, existing destination unchanged")
      let name = "Only-local.txt"
      let source = reopened.appendingPathComponent(name)
      let versions = [Data("earlier".utf8), Data("changed".utf8)]
      var saved = [EditSession.RecoveryCopy]()
      for (index, body) in versions.enumerated() {
        try body.write(to: source, options: .atomic)
        for _ in 0..<100 {
          saved = try await session.recoveryCopies().filter { $0.path == name }
          if saved.count == index + 1, !model.busy { break }
          try await Task.sleep(for: .milliseconds(100))
        }
        guard saved.count == index + 1, try await !session.captureDraft(name),
          try await session.automaticChange(name) == nil
        else { throw Failure("Missing or duplicate local version") }
      }
      try FileManager.default.removeItem(at: source)
      guard try await !session.captureDraft(name) else { throw Failure("Saved deletion") }
      for (index, item) in saved.reversed().enumerated() {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
          UUID().uuidString)
        try await session.exportCopy(item, to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard try Data(contentsOf: temp) == versions[index] else {
          throw Failure("Exported a different revision")
        }
      }
      guard await disk.storage.statistics().requests == 0, try Journal.pending(p.id).isEmpty,
        session.drafts.paths[name] != nil
      else { throw Failure("Local history contacted the server") }
      let events = try await disk.storage.fileHistory.items()
      guard events.filter({ $0.action == .draft && $0.result == .local }).count == 2,
        events.filter({ $0.action == .export && $0.result == .local }).count == 3,
        events.filter({ $0.action == .upload && $0.result == .confirmed }).count == 1,
        events.allSatisfy({ $0.version != nil })
      else { throw Failure("Wrong activity after remount") }
      print("PASS searchable local and confirmed history survives remount")
      monitor.pause()
      guard try await session.drafts.markReviewed(session.drafts.review) else {
        throw Failure("Couldn't acknowledge local history")
      }
      print("PASS offline event history, deletion, two exports, no upload or network access")
    }
    if automatic {
      guard model.automaticStatus[p.id] == .watching(0) else {
        throw Failure("Not watching after remount")
      }
      try Data("preserved draft".utf8).write(
        to: reopened.appendingPathComponent("Disconnect.txt"))
      for _ in 0..<150 {
        if case .paused = model.automaticStatus[p.id] { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      let pending = try Journal.pending(p.id)
      guard case .paused = model.automaticStatus[p.id], pending.count == 1,
        let record = pending.first,
        try Data(contentsOf: PendingUpload(folder: record).file)
          == Data("preserved draft".utf8)
      else { throw Failure("Failure did not pause automatic uploads") }
      model.automatic[p.id]?.start()
      guard case .paused = model.automaticStatus[p.id] else {
        throw Failure("Replayed an unresolved upload")
      }
      try FileManager.default.removeItem(at: record)
      model.refreshPending()
      await model.waitForPending()
      print("PASS • offline upload paused, local recovery, no replay")
    }
    await model.eject(p.id)
    guard model.mounts[p.id] == nil else { throw Failure("Offline ejection failed") }
    report("offline eject")
    try FileManager.default.removeItem(at: EditSession.directory(p.id))
    if upgrade { try FileManager.default.removeItem(at: DiskExpansion.archive(p.id)) }
    try model.remove(p.id)
    print(
      "PASS • offline remount after server shutdown, content review, selected upload, pending draft, ejection"
    )
  }
#endif
