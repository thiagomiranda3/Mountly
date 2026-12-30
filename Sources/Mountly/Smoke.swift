#if DEBUG || MOUNTLY_BENCH
  import BadgeKit
  import Combine
  import SwiftUI
  import MountCore

  @MainActor func capture(_ view: some View, _ name: String) throws {
    guard ProcessInfo.processInfo.environment["MOUNTLY_RENDER"] != nil else { return }
    let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
    host.frame.size = host.fittingSize
    host.layoutSubtreeIfNeeded()
    try savePreview(host, name: name)
  }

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

  @MainActor func savePreview(_ host: NSView, name: String) throws {
    guard let folder = ProcessInfo.processInfo.environment["MOUNTLY_RENDER"] else { return }
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
      throw Failure("Invalid view size")
    }
    host.cacheDisplay(in: host.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(
      to: URL(filePath: folder).appendingPathComponent(name + ".png"))
  }
  #if DEBUG
    @MainActor private func previewFixture(_ model: Manager) async throws {
      let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let source = base.appendingPathComponent("Studio SSD")
      let target = base.appendingPathComponent("Archive")
      let fm = FileManager.default
      defer { try? fm.removeItem(at: base) }
      for folder in [source, target] {
        try fm.createDirectory(
          at: folder.appendingPathComponent("2026"), withIntermediateDirectories: true)
        try Data("One".utf8).write(to: folder.appendingPathComponent("Catalog.csv"))
      }
      try fm.createDirectory(
        at: source.appendingPathComponent("Briefs"), withIntermediateDirectories: true)
      try Data().write(to: target.appendingPathComponent("Briefs"))
      try Data("old".utf8).write(to: target.appendingPathComponent("Cover.png"))
      try Data(count: 3000).write(to: source.appendingPathComponent("Cover.png"))
      try Data().write(to: target.appendingPathComponent("Local.txt"))
      try Data().write(to: target.appendingPathComponent("Notes.md"))
      try Data().write(to: source.appendingPathComponent("NOTES.md"))
      try Data(count: 2183).write(
        to: source.appendingPathComponent(
          "Projeto de demonstração com caminho longo e documentação.pdf"))
      for index in 0..<135 {
        let path = "2026/IMG-\(index).png"
        try Data(count: 16 << 10).write(to: source.appendingPathComponent(path))
        if index < 120 {
          try Data(repeating: index < 112 ? 1 : 0, count: 16 << 10).write(
            to: target.appendingPathComponent(path))
        }
      }
      let readme = Data(
        "Bem-vindo ao Mountly!\nEste volume de demonstração funciona sem internet.\n".utf8)
      try readme.write(to: target.appendingPathComponent("Leia-me.txt"))
      let old = try fm.contentsOfDirectory(atPath: target.path).sorted()
      let controller = TransferPreviewWindow(model, from: .local(source), to: .local(target))
      model.transferPreview = controller
      let window = controller.window
      guard let host = window.contentView else { throw Failure("Missing transfer preview") }
      func findTable(_ view: NSView) -> NSTableView? {
        if let found = view as? NSTableView { return found }
        for item in view.subviews {
          if let found = findTable(item) { return found }
        }
        return nil
      }
      for (name, size) in [
        ("preview", NSSize(width: 716, height: 534)),
        ("compact-preview", NSSize(width: 640, height: 430)),
      ] {
        window.setContentSize(size)
        for _ in 0..<80 {
          host.layoutSubtreeIfNeeded()
          if findTable(host)?.numberOfRows == 100 { break }
          try await Task.sleep(for: .milliseconds(25))
        }
        guard let table = findTable(host), table.numberOfRows == 100, table.numberOfColumns == 3
        else {
          throw Failure("Preview table did not load")
        }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        try savePreview(host, name: name)
      }
      window.close()
      guard model.transferPreview == nil,
        try fm.contentsOfDirectory(atPath: target.path).sorted() == old
      else { throw Failure("Preview window retained or files changed") }

      let content = try await TransferPreview.load(from: .local(source), to: .local(target))
      let group = try await content.matching(action: .unchecked, query: "2026/")
      let files = try await content.selectContents(group)
      guard files.count == 120, files.bytes == 120 * 32 * 1024, files.remoteBytes == 0 else {
        throw Failure("Wrong content selection")
      }
      try capture(
        ContentReviewView(plan: content, matching: group, batch: files), "contents-review")
      try capture(
        ContentReviewView(
          plan: content, matching: group, batch: files,
          sample: .reading(number: 82, path: "2026/IMG-81.png", bytes: 2654208)),
        "contents-progress")
      let report = try await files.check()
      guard report.count(.identical) == 8, report.count(.different) == 112,
        report.count(.uncertain) == 0
      else { throw Failure("Wrong comparison result") }
      try capture(
        ContentReviewView(
          plan: content, matching: nil, report: report, outcome: report.firstOutcome),
        "contents-report")
      let returning = NSHostingView(
        rootView: PreviewResults(model: model, plan: content, lastCheck: report)
          .frame(width: 600, height: 330)
          .background(Color(nsColor: .windowBackgroundColor)))
      let previewHost = NSWindow(
        contentRect: NSRect(origin: .zero, size: returning.fittingSize), styleMask: [.titled],
        backing: .buffered, defer: false)
      previewHost.isReleasedWhenClosed = false
      previewHost.contentView = returning
      defer { previewHost.close() }
      for _ in 0..<80 {
        returning.layoutSubtreeIfNeeded()
        if findTable(returning)?.numberOfRows == 100 { break }
        try await Task.sleep(for: .milliseconds(25))
      }
      guard findTable(returning)?.numberOfRows == 100 else {
        throw Failure("Returning to the preview lost its rows")
      }
      try await Task.sleep(for: .milliseconds(100))
      returning.layoutSubtreeIfNeeded()
      guard let table = findTable(returning), table.rows(in: table.visibleRect).length > 0 else {
        throw Failure("Preview table has no visible content")
      }
      try savePreview(returning, name: "contents-return")
      try await content.revalidate()

      var profile = Profile()
      profile.name = "Studio"
      profile.kind = .demo
      let storage = try Storage(Account(profile))
      let plan = try await TransferPreview.load(from: .remote(storage, ""), to: .local(target))
      let checked = try await plan.selectContents()
      guard checked.count == 1, checked.remoteBytes == 0,
        try await checked.check().count(.identical) == 1
      else {
        throw Failure("Demo verification read unexpected files")
      }
      let picked = try await plan.matching(action: .create, query: "pdf")
      let selected = try await plan.selectAdditions(picked)
      let review = try await selected.prepare()
      guard selected.files == 1, selected.folders == 1, selected.bytes < 1 << 20 else {
        throw Failure("Unexpected preview filter")
      }
      let active = TransferPreviewWindow(model, from: .remote(storage, ""), to: .local(target))
      active.window.setContentSize(NSSize(width: 640, height: 430))
      guard let view = active.window.contentView else { throw Failure("Missing actions") }
      for _ in 0..<80 {
        view.layoutSubtreeIfNeeded()
        if findTable(view)?.numberOfRows == plan.items.count { break }
        try await Task.sleep(for: .milliseconds(25))
      }
      try await Task.sleep(for: .milliseconds(100))
      guard findTable(view)?.numberOfRows == plan.items.count else {
        throw Failure("Missing filtered download rows")
      }
      try savePreview(view, name: "preview-actions")
      active.window.close()
      try capture(
        AdditionReviewView(
          model: model, plan: plan, matching: picked, selection: selected, review: review),
        "review-additions")
      do {
        try await model.startAdditions(review)
        throw Failure("Detached volume accepted")
      } catch let issue as Failure where issue.status == 412 {}
      guard try fm.contentsOfDirectory(atPath: target.path).sorted() == old else {
        throw Failure("Detached review modified the destination")
      }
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
      print("PASS previous version from a real pending SFTP upload, no network on disclosure, local edit unchanged")
    }

    @MainActor private func exercisePreparation(
      _ model: Manager, _ id: UUID, _ event: UUID, _ path: String
    ) throws {
      let size: Int64 = 128 << 20
      func deliver(_ sample: UploadSample) throws -> UploadProgress {
        model.changed(id, UploadEvent(id: event, path: path, stage: .progress(sample)))
        guard let job = model.uploads[id]?[event] else { throw Failure("Missing upload") }
        return job
      }
      let input = try deliver(.preparing(.init(phase: .receiving, bytes: size / 4, total: nil)))
      let saving = try deliver(
        .preparing(.init(phase: .copyingSnapshot, bytes: size / 2, total: size)))
      let checking = try deliver(
        .preparing(.init(phase: .checkingSnapshot, bytes: size / 8, total: size)))
      let aggregate = VolumeTransferSummary(copy: nil, uploads: [event: checking]).progress
      guard input.total == 0, input.done == 0, input.status.contains(L("Recebendo no Mac")),
        saving.done == 0, saving.status.hasSuffix("50%"),
        checking.status.hasSuffix("12%"), checking.rate.bytesPerSecond == nil,
        aggregate.completed == 0, aggregate.total == size, aggregate.bytesPerSecond == 0,
        aggregate.remaining == nil
      else { throw Failure("Local bytes counted toward network progress") }
      try capture(
        VStack(alignment: .leading, spacing: 14) {
          UploadDetails(job: input)
          Divider()
          UploadDetails(job: saving)
          Divider()
          UploadDetails(job: checking)
        }.padding().frame(width: 330), "upload-preparation")
      let received = try deliver(.sending(size / 2, size))
      _ = try deliver(.sending(0, size))
      let stale = try deliver(.preparing(.init(phase: .checkingDestination, bytes: 0, total: nil)))
      guard received.status == stale.status, stale.done == size / 2, stale.preparation == nil,
        stale.status == L("Enviando ") + "50%"
      else { throw Failure("Stale progress update") }
      print("PASS local phases, aggregate excludes local traffic, no stale rollback")
    }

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
      let draft = try await FinderSelection.batch([point.appendingPathComponent("Draft.txt")],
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
      print("PASS held preflight kept the volume responsive across session reset, new save and foreground work")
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
  #endif
  @MainActor func smokeTest(_ model: Manager) async {
    var ids = [UUID]()
    do {
      try await Task.sleep(for: .milliseconds(200))
      guard NSApp.activationPolicy() == .accessory else { throw Failure("Dock icon enabled") }
      #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["MOUNTLY_PREVIEW_UI"] == "1" {
          try await previewFixture(model)
          print("PASS preview, two pages, 120 filtered reads, results, close and no disk changes")
          exit(0)
        }
        if env["MOUNTLY_CACHE_UI"] == "1" {
          let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
          let parent = base.appendingPathComponent("Studio SSD")
          let fm = FileManager.default
          try fm.createDirectory(at: parent, withIntermediateDirectories: true)
          defer { try? fm.removeItem(at: base) }
          guard Manager.defaults !== UserDefaults.standard, model.cacheFolder == .standard else {
            throw Failure("Expected isolated settings")
          }
          Manager.defaults.set(512, forKey: "diskMiB")
          let review = try CacheLocation.Review(parent)
          try capture(CacheSettings(model: model, diskMiB: 512, pending: review), "cache-review")
          let selected = try review.create()
          try model.selectCacheFolder(selected, mib: 512)
          let saved = try await model.archive(includeNetworks: false)
          let body = String(decoding: try saved.encoded(), as: UTF8.self)
          guard model.cacheFolder == .custom(selected), CacheFolder.read() == .custom(selected),
            !body.contains("Studio SSD"), !body.contains(CacheFolder.key),
            saved.performance["diskMiB"] == 512, await model.clearDiskCache()
          else { throw Failure("Cache location leaked or was not remembered") }
          try capture(
            Preferences(model: model, tab: 1).defaultAppStorage(Manager.defaults), "cache-settings")
          try capture(CacheSettings(model: model, diskMiB: 512, available: true), "cache-location")
          let hidden = base.appendingPathComponent("temporarily-removed")
          try fm.moveItem(at: selected.directory, to: hidden)
          guard !(await model.clearDiskCache()) else { throw Failure("Purged missing volume") }
          try capture(
            CacheSettings(model: model, diskMiB: 512, available: false), "cache-unavailable")
          try fm.moveItem(at: hidden, to: selected.directory)
          guard await model.clearDiskCache() else { throw Failure("Cache did not reconnect") }
          Manager.defaults.set(Data([0]), forKey: CacheFolder.key)
          guard CacheFolder.read() == .unavailable else {
            throw Failure("Accepted invalid cache location")
          }
          Manager.defaults.set(0, forKey: "diskMiB")
          try model.selectCacheFolder(nil, mib: 0)
          guard model.cacheFolder == .standard, CacheFolder.read() == .standard else {
            throw Failure("Could not restore default location")
          }
          try fm.removeItem(at: base)
          print("PASS local cache folder, preview, removal, return and portable settings")
          exit(0)
        }
        if env["MOUNTLY_RECEIVER_UI"] == "1" {
          var p = Profile()
          p.kind = .demo
          p.name = "Studio"
          try model.save(Account(p))
          let path = "Drafts/Original.bin"
          let reason = L("Espaço insuficiente no Mac.")
          for _ in 0..<2 {
            model.changed(p.id, UploadEvent(id: UUID(), path: path, stage: .refused(reason)))
          }
          let advice = L("Salve uma cópia local antes de fechar o arquivo.")
          guard let issue = model.issues[p.id], issue.contains(advice), issue.contains(reason),
            model.history.count == 1, model.history.first?.text.hasSuffix("Original.bin") == true,
            model.transfers[p.id] == nil
          else { throw Failure("Missing or duplicate refusal message") }
          try capture(Panel(model: model), "upload-refused")
          model.changed(p.id, UploadEvent(id: UUID(), path: "Other.bin", stage: .confirmed))
          guard model.issues[p.id] == issue else { throw Failure("Cleared an unrelated warning") }
          model.changed(p.id, UploadEvent(id: UUID(), path: path, stage: .confirmed))
          guard model.issues[p.id] == nil else { throw Failure("Stale refusal") }
          let event = UUID()
          model.changed(p.id, UploadEvent(id: event, path: path, stage: .receiving))
          try exercisePreparation(model, p.id, event, path)
          model.changed(p.id, UploadEvent(id: event, path: path, stage: .failed(reason)))
          model.changed(
            p.id, UploadEvent(id: event, path: path, stage: .progress(.sending(64, 64))))
          guard let saved = model.issues[p.id], !saved.contains(advice),
            model.transfers[p.id] == nil, model.uploads[p.id]?.isEmpty == true
          else { throw Failure("Incorrect pending warning") }
          print(
            "PASS rejected before staging, deduplicated, saved locally, confirmed and pending states"
          )
          exit(0)
        }
        if let count = env["MOUNTLY_COUNT_TEST"].flatMap(Int.init) {
          try await PendingMeter.burst(model, count: count)
          exit(0)
        }
        if let count = env["MOUNTLY_PENDING_TEST"].flatMap(Int.init) {
          try await PendingMeter.run(model, count: count)
          try await exerciseOfflineS3History(model)
          exit(0)
        }
        if env["MOUNTLY_DIRECTORY_TEST"] == "1" {
          try await DirectoryProbe.run(model)
          exit(0)
        }
        if env["MOUNTLY_PROFILE_TEST"] == "1" {
          try await ProfileListProbe.run(model) { model, name in
            try capture(Panel(model: model), name)
          }
          exit(0)
        }
        if env["MOUNTLY_EXPLORER_UI"] == "1" {
          guard let port = env["MOUNTLY_EXPLORER_PORT"].flatMap(Int.init) else {
            throw Failure("Missing explorer fixture")
          }
          try await OpeningProbe.run(model, port: port)
          exit(0)
        }
        if env["MOUNTLY_RULE_CAPTIONS"] == "1" {
          try await RuleProbe.run(model)
          exit(0)
        }
        if env["MOUNTLY_RULES_TEST"] == "1" {
          try await RuleProbe.exerciseMounts(model, ids: &ids)
          exit(0)
        }
        if env["MOUNTLY_BACKUP_TEST"] == "1" {
          var profile = Profile()
          profile.kind = .demo
          profile.name = "Workshop"
          profile.port = 0
          try model.save(Account(profile))
          ids.append(profile.id)
          Manager.defaults.set(["Exemplos"], forKey: profile.favoritesKey)
          var other = Profile()
          other.name = "Catalog"
          other.kind = .demo
          try model.save(Account(other))
          ids.append(other.id)
          let archive = try await SettingsArchive.read(
            model.archive(includeNetworks: false).encoded())
          guard archive.connections.count == 2, let record = archive.connections.first else {
            throw Failure("Missing archive settings")
          }
          try capture(BackupReview(model: model, archive: archive), "backup")
          var s3 = Profile()
          s3.kind = .s3
          s3.localDisk = true
          s3.largeCatalog = true
          try capture(
            LargeCatalogOption(profile: .constant(s3)).padding().frame(width: 335), "catalog")
          var ftp = s3
          ftp.kind = .ftp
          try capture(
            LargeCatalogOption(profile: .constant(ftp)).padding().frame(width: 335), "catalog-ftp")
          s3.s3Class = .intelligent
          try capture(
            S3ClassPicker(profile: .constant(s3)).padding().frame(width: 333), "storage-class")
          var draft = try record.draft()
          do {
            try model.save(draft, restoring: record, restoreFavorites: true)
            throw Failure("Accepted duplicate name")
          } catch let error as Failure where error.message == L("Este nome já está em uso.") {}
          draft.profile.name = "Workshop 2"
          try model.save(draft, restoring: record, restoreFavorites: true)
          ids.append(draft.profile.id)
          guard model.profiles.count == 3, draft.profile.id != profile.id,
            Manager.defaults.stringArray(forKey: draft.profile.favoritesKey) == ["Exemplos"],
            Manager.defaults.stringArray(forKey: profile.favoritesKey) == ["Exemplos"]
          else {
            throw Failure("Target mismatch during backup restore")
          }
          var redirected = try record.draft()
          redirected.profile.name = "Workshop 3"
          redirected.profile.root = "changed"
          try model.save(redirected, restoring: record, restoreFavorites: true)
          ids.append(redirected.profile.id)
          guard Manager.defaults.object(forKey: redirected.profile.favoritesKey) == nil,
            model.mounts.isEmpty
          else { throw Failure("Unexpected favorites or automatic mount") }
          var plain = try record.draft()
          plain.profile.name = "Workshop 4"
          try model.save(plain, restoring: record)
          ids.append(plain.profile.id)
          guard Manager.defaults.object(forKey: plain.profile.favoritesKey) == nil else {
            throw Failure("Restored favorites without approval")
          }
          for id in ids { try model.remove(id) }
          print("PASS backup restore, duplicate, distinct IDs, scoped favorites and no mounts")
          exit(0)
        }
        if env["MOUNTLY_CONNECTION_EDITOR"] == "1" {
          try await ConnectionEditorProbe.exercise(model)
          exit(0)
        }
        if let port = env["MOUNTLY_RENAME_UI_PORT"].flatMap(Int.init) {
          try await DAVRenameProbe.run(model, port: port)
          exit(0)
        }
        if env["MOUNTLY_CLOUD_LOGIN"] == "1" {
          try await CloudWindowProbe.exercise(model)
          exit(0)
        }
        if env["MOUNTLY_REMOTE_CHOICES"] == "1" {
          try await CloudRemoteProbe.exercise()
          exit(0)
        }
        if env["MOUNTLY_LIMIT_TEST"] == "1" {
          guard !model.updates.enabled, !model.updates.checking,
            !UpdateInstaller.personalInstallation(Bundle.main.bundleURL)
          else { throw Failure("Updates must be opt-in and restricted to the installed app") }
          model.updates.launch(model)
          guard !model.updates.checking else { throw Failure("Unexpected automatic query") }
          model.updates.setEnabled(true, model: model)
          guard model.updates.enabled, !model.updates.staging, !model.updates.checking,
            !model.updates.result.isEmpty
          else { throw Failure("The preview bundle must defer automatic installation") }
          try capture(Preferences(model: model, tab: 2), "preferences-updates")
          model.updates.setEnabled(false, model: model)
          guard !model.updates.enabled, model.updates.result.isEmpty else {
            throw Failure("Update opt-out did not reset the state")
          }
          print("PASS update defaults, deferred staging and opt-out")
          try await ExpansionProbe.exercise(model)
          exit(0)
        }
        if env["MOUNTLY_MANAGER_TEST"] == "1", let values = env["MOUNTLY_TEST_PORTS"],
          let hosts = env["MOUNTLY_TEST_HOSTS"]
        {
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
            guard let point = model.mounts[id], let session = model.bridges[id]?.edits,
              let uploads = model.automatic[id], model.openingSessions.isEmpty,
              model.sessionEvents != nil
            else { throw Failure("Automatic connection unavailable \(kind) \(model.issues)") }
            if kind == .s3 {
              guard case .paused = model.automaticStatus[id],
                model.bridges[id]?.storage.sessionGeneration == 1, model.issues[id] != nil,
                model.reports[id] == nil
              else { throw Failure("Missing review after network change during mount") }
              await model.reconnect(id)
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
              if model.history.first?.text == L("Envio automático") + " · Local.txt" && !model.busy
              {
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
            try FileManager.default.removeItem(at: EditSession.directory(id))
            try model.remove(id)
            try FileManager.default.removeItem(at: update)
            model.history.removeAll()
            print("PASS • automatic upload and bidirectional review", kind)
          }
          exit(0)
        }
        if env["MOUNTLY_EDIT_SMOKE"] == "1", let port = env["MOUNTLY_BENCH_SFTP"].flatMap(Int.init),
          let known = env["MOUNTLY_TEST_HOSTS"]
        {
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
          try model.save(Account(p, secret: "fixture-only"))
          model.mount(Summary(p))
          for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
          do {
            guard let point = model.mounts[p.id], let session = model.bridges[p.id]?.edits else {
              throw Failure("Editable mount failed: \(model.issues)")
            }
            guard let serviceBridge = model.bridges[p.id] else {
              throw Failure("Missing service volume")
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
            await model.eject(p.id)
            guard model.mounts[p.id] == nil else { throw Failure("Ejection failed") }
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
          model.mount(Summary(p))
          for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
          guard let reopened = model.mounts[p.id], let disk = model.bridges[p.id],
            try Data(contentsOf: reopened.appendingPathComponent("Untouched.bin"))
              == Data(repeating: 42, count: 1 << 20),
            try await disk.edits?.review(compareContent: true).map(\.path) == ["Draft.txt"],
            await disk.storage.statistics().requests == 0
          else { throw Failure("Disconnected disk unavailable") }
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
          try FileManager.default.removeItem(at: EditSession.directory(p.id))
          try model.remove(p.id)
          print(
            "PASS • offline remount after server shutdown, content review, selected upload, pending draft, ejection"
          )
          exit(0)
        }
      #endif
      if let delay = ProcessInfo.processInfo.environment["MOUNTLY_BENCH_SECONDS"].flatMap(Int.init),
        delay >= 5
      {
        let env = ProcessInfo.processInfo.environment
        let counts =
          env["MOUNTLY_BENCH_COUNTS"]?.split(separator: ",").compactMap { Int($0) } ?? [1, 5, 10]
        guard !counts.isEmpty, counts.allSatisfy({ (1...32).contains($0) }) else {
          throw Failure("Invalid benchmark size")
        }
        let sequence =
          env["MOUNTLY_BENCH_PRESSURE"]?.split(separator: ",").map(String.init)
          ?? Array(repeating: "system", count: counts.count)
        guard sequence.count == counts.count,
          sequence.allSatisfy({ ["normal", "warning", "critical", "system"].contains($0) })
        else { throw Failure("Invalid pressure sequence") }
        let windows = env["MOUNTLY_BENCH_WINDOWS"]?.components(separatedBy: ",")
        if let windows {
          guard windows.count == counts.count, env["MOUNTLY_BENCH_CYCLES"] == "1",
            env["MOUNTLY_BENCH_DIGEST"] != nil, windows.allSatisfy({ $0 == "0" || $0 == "512" })
          else { throw Failure("Expected an automatic or fixed read window per cycle") }
        }
        func clearTrial() async throws {
          for id in ids {
            await model.eject(id)
            guard model.mounts[id] == nil else { throw Failure("Volume busy") }
            if env["MOUNTLY_BENCH_EDIT"] == "1" {
              try FileManager.default.removeItem(at: EditSession.directory(id))
            }
            try model.remove(id)
          }
          ids.removeAll()
          guard model.mounts.isEmpty else { throw Failure("Volume busy") }
        }
        for (index, count) in counts.enumerated() {
          if let windows {
            Manager.defaults.set(windows[index] == "0" ? 0 : 512, forKey: "cache")
          }
          while ids.count < count {
            var p = Profile()
            p.kind = .demo
            p.name = "Bench " + String(p.id.uuidString.prefix(8))
            p.localDisk = env["MOUNTLY_BENCH_LOCAL"] == "1"
            p.hideLocalDisk = env["MOUNTLY_BENCH_HIDDEN"] == "1"
            if let port = env["MOUNTLY_BENCH_S3_PORT"].flatMap(Int.init) {
              p.kind = .s3
              p.bucket = "large-copy"
              p.host = "127.0.0.1"
              p.port = port
              p.user = "fixture"
              p.allowPlain = true
            } else if let port = env["MOUNTLY_BENCH_SFTP"].flatMap(Int.init),
              let known = env["MOUNTLY_TEST_HOSTS"]
            {
              p.kind = .sftp
              p.host = "127.0.0.1"
              p.port = port
              p.known = known
              p.user = "fixture"
              if env["MOUNTLY_BENCH_EDIT"] == "1" {
                p.localEdits = true
                p.autoUpload =
                  env["MOUNTLY_BENCH_AUTO"] == "1"
                  || (env["MOUNTLY_BENCH_AUTO"] == "mixed" && ids.count % 2 == 0)
                p.readOnly = false
              }
            }
            ids.append(p.id)
            try model.save(Account(p, secret: "fixture-only"))
            model.mount(Summary(p))
            if ids.count % 4 == 0 {
              for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
              guard model.mounts.count == ids.count else { throw Failure("Mount batch failed") }
            }
          }
          for _ in 0..<150 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
          guard model.mounts.count == count else { throw Failure("Mount failed") }
          try await Task.sleep(for: .seconds(2))
          if env["MOUNTLY_BENCH_LOCAL"] == "1" {
            for point in model.mounts.values {
              guard try point.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
              else { throw Failure("Expected local volume") }
            }
          }
          if env["MOUNTLY_BENCH_EDIT"] == "1" {
            for id in ids {
              guard model.bridges[id]?.edits != nil, let point = model.mounts[id] else {
                throw Failure("Expected editable disk")
              }
              if env["MOUNTLY_BENCH_OFFLINE"] == "1", let session = model.bridges[id]?.edits {
                try await session.prepareOffline(control: DownloadControl()) { _, _ in }
                guard try await session.offlinePlan().ready else {
                  throw Failure("Not available offline")
                }
              }
              let draft = point.appendingPathComponent("Draft.txt")
              if model.bridges[id]?.storage.profile.autoUpload == true {
                guard model.automaticStatus[id] == .watching(0) else {
                  throw Failure("Observer unavailable")
                }
                continue
              }
              if !FileManager.default.fileExists(atPath: draft.path) {
                try Data("unpublished".utf8).write(to: draft)
              }
            }
            try await Task.sleep(for: .seconds(2))
          }
          let level = sequence[index]
          let pool = Storage.benchmarkPressure(level)
          if let digest = env["MOUNTLY_BENCH_DIGEST"] {
            guard let id = ids.first, let point = model.mounts[id], count == 1,
              let profile = model.bridges[id]?.storage.profile, profile.readOnly,
              profile.kind == .sftp || profile.kind == .s3
            else { throw Failure("Expected one read-only SFTP or S3 disk") }
            let initial = try await IdleSample(model)
            let file = point.appendingPathComponent(
              profile.kind == .s3 ? "sample.bin" : "Fixture.bin")
            try await IdleSample.readFixture(at: file, digest: digest)
            let loaded = try await IdleSample(model)
            let delay = loaded.instant - initial.instant
            guard loaded.bytes > initial.bytes else { throw Failure("Expected a remote read") }
            print(
              "LOAD", delay, "footprint", initial.footprint, loaded.footprint, "peak", loaded.peak,
              "cache", loaded.cached, "requests", loaded.requests - initial.requests,
              "bytes", loaded.bytes - initial.bytes, "cpu_us",
              loaded.microseconds - initial.microseconds,
              "window_KiB", Manager.defaults.integer(forKey: "cache"))
          }
          if level == "warning" || level == "critical" {
            for bridge in model.bridges.values { bridge.storage.refresh() }
          }
          let warmup = env["MOUNTLY_BENCH_WARMUP"].flatMap(Int.init) ?? 0
          if warmup > 0 { try await Task.sleep(for: .seconds(warmup)) }
          let lastDelay = env["MOUNTLY_BENCH_LAST_SECONDS"].flatMap(Int.init) ?? delay
          let seconds = index == counts.count - 1 ? max(delay, lastDelay) : delay
          print(
            "START", count, "automatic", model.automatic.count, "cycle", index + 1,
            "pressure", level, "pool", pool, "duration", seconds)
          fflush(nil)
          let before = try await IdleSample(model)
          try await Task.sleep(for: .seconds(seconds))
          let after = try await IdleSample(model)
          guard model.mounts.count == count, !model.busy else {
            throw Failure("Lost volume or unexpected activity")
          }
          after.report(since: before)
          print("END", count)
          fflush(nil)
          // Keep the state stable until the sampler has read the final RSS/CPU values.
          try await Task.sleep(for: .seconds(3))
          if env["MOUNTLY_BENCH_CYCLES"] == "1" {
            try await clearTrial()
            try await Task.sleep(for: .seconds(4))
            let sample = try await IdleSample(model)
            print("DETACHED", index + 1, "footprint", sample.footprint, "rss", sample.rss)
            fflush(nil)
            try await Task.sleep(for: .seconds(2))
          }
        }
        try await clearTrial()
        exit(0)
      }
      var stub = Profile()
      stub.name = "Mountly smoke test"
      stub.host = "localhost"
      stub.user = "test"
      stub.kind = .dav
      let fake = Account(stub, secret: UUID().uuidString)
      try model.save(fake)
      let restored = try model.account(for: Summary(stub))
      try model.remove(stub.id)
      guard restored.secret == fake.secret else { throw Failure("Keychain roundtrip") }
      try capture(Panel(model: model), "empty")
      for kind in [Provider.sftp, .dav, .ftp, .ftps, .implicitFTPS, .s3, .nfs, .smb] {
        var profile = Profile()
        profile.port = kind.port
        profile.kind = kind
        for width in [CGFloat(335), 368] {
          func editor(_ expanded: Bool) -> some View {
            Editor(model: model, account: Account(profile), close: {}, advanced: expanded)
              .frame(width: width)
          }
          let small = NSHostingView(rootView: editor(false)).fittingSize
          let large = NSHostingView(rootView: editor(true)).fittingSize
          guard small.height == large.height, small.height > 0 else {
            throw Failure("Unstable connection limits layout for " + kind.rawValue)
          }
          if kind.native && width == 368 {
            try capture(editor(false), kind == .nfs ? "nfs" : "smb")
            if kind == .smb {
              var native = profile
              native.name = "Estúdio"
              let check = ShareCheck()
              model.shareChecks[native.id] = check
              let details = VolumeDetails(model: model, summary: Summary(native), back: {})
              try capture(details, "share-check")
              check.local = URL(filePath: "/Volumes/Local/Gravação · teste com nome muito extenso.mov")
              check.remote = URL(filePath: "/Volumes/Studio/Gravação.mov")
              check.result = ShareCheck.Report(
                local: (1_048_811_931_246, String(repeating: "fa2c", count: 16)),
                remote: (1_048_811_931_246, String(repeating: "bd15", count: 16)))
              try capture(details, "share-difference")
              model.shareChecks[native.id] = nil
            }
          }
          if kind.protectedFTP && width == 368 {
            try capture(editor(false), kind == .implicitFTPS ? "implicit-ftps" : "ftps")
          }
          if kind == .sftp && width == 368 {
            try capture(editor(false), "edit")
            try capture(editor(true), "limits")
          }
        }
      }
      for _ in 0..<2 {
        var p = Profile()
        p.kind = .demo
        p.name = "Mountly " + String(p.id.uuidString.prefix(5))
        p.localDisk = ids.isEmpty
        ids.append(p.id)
        try model.save(Account(p))
        if p.localDisk == true {
          try await model.mountFromShortcut(Summary(p))
        } else {
          model.mount(Summary(p))
        }
      }
      for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      guard model.mounts.count == 2 else {
        throw Failure("Could not mount both demos \(model.issues)")
      }
      do {
        let selected = try await VolumeQuery().entities(for: [ids[0], UUID()])
        guard selected.map(\.id) == [ids[0]],
          await model.shortcutStatus(ids[0]) == L("Montado")
        else { throw Failure("Shortcut profile resolution failed") }
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copied = try await model.shortcutCopy(ids[0], source: "Leia-me.txt", directory: folder)
        let expected = try Data(contentsOf: copied)
        guard !expected.isEmpty else { throw Failure("Empty shortcut copy") }
        for name in ["Leia-me.txt", "../outside", "/Leia-me.txt"] {
          do {
            _ = try await model.shortcutCopy(ids[0], source: name, directory: folder)
          } catch { continue }
          throw Failure("Shortcut did not refuse path")
        }
        guard try Data(contentsOf: copied) == expected else { throw Failure("Overwritten copy") }
        model.working[ids[0]] = "busy"
        do {
          try await model.shortcutEject(ids[0])
        } catch { model.working[ids[0]] = nil }
        guard model.working[ids[0]] == nil, model.mounts[ids[0]] != nil else {
          throw Failure("Shortcut ignored busy disk")
        }
        print("PASS Shortcuts profile, mount, status, verified copy and busy disk")
        #if DEBUG
          try await exerciseCopyInspection(model, id: ids[1], other: ids[0], root: folder)
          try await exerciseFileSelection(model, id: ids[1], other: ids[0])
        #endif
      }
      do {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for id in ids {
          guard let root = model.mounts[id], let bridge = model.bridges[id] else {
            throw Failure("No volume")
          }
          let file = root.appendingPathComponent("Leia-me.txt")
          let folder = root.appendingPathComponent("Exemplos")
          let initial = await bridge.storage.statistics()
          let paths = ["Leia-me.txt", "Exemplos/Leia-me.txt"]
          let blank = try await model.finderState(id, bridge: bridge, paths: paths)
          model.copies[id] = CopyJob(id: id, path: "display", control: DownloadControl(),
            indicatorPaths: [paths[0]])
          let active = try await model.finderState(id, bridge: bridge, paths: paths)
          model.copies[id]?.paused = true
          let paused = try await model.finderState(id, bridge: bridge, paths: paths)
          model.copies[id] = nil
          guard blank == [.none, .none], active == [.transfer, .none], paused == blank,
            await bridge.storage.statistics().requests == initial.requests else {
            throw Failure("Finder state used the wrong path or requested server data")
          }
          print("PASS exact Finder transfer status, pause and no requests", bridge.isLocal)
          for url in [file, folder] {
            board.clearContents()
            guard board.writeObjects([url as NSURL]) else { throw Failure("No test pasteboard") }
            let selection = try FinderSelection.input(board)
            let item = try await FinderSelection.batch(selection, root: root, bridge: bridge).first
            guard item.directory == (url == folder), item.path == url.lastPathComponent,
              item.id == id, item.actions == [.save]
            else { throw Failure("Incorrect Finder selection") }
          }
          board.clearContents()
          guard board.writeObjects([file as NSURL, folder as NSURL]),
            let batch = try? await FinderSelection.batch(
              FinderSelection.input(board), root: root, bridge: bridge),
            batch.names == ["Leia-me.txt": false, "Exemplos": true], batch.actions == [.save],
            batch.paths == ["Leia-me.txt", "Exemplos"], batch.parent.isEmpty,
            (try? await FinderSelection.batch([file, file], root: root, bridge: bridge)) == nil,
            (try? await FinderSelection.batch(
              [file, folder.appendingPathComponent("Montanha.pdf")], root: root, bridge: bridge))
              == nil,
            (try? await FinderSelection.batch(
              Array(repeating: file, count: 257), root: root, bridge: bridge)) == nil,
            (try? await FinderSelection.resolve(root, root: root, bridge: bridge)) == nil,
            (try? await FinderSelection.resolve(URL.temporaryDirectory, root: root, bridge: bridge))
              == nil,
            await bridge.storage.statistics().bytes == initial.bytes
          else { throw Failure("Invalid selection accepted or content downloaded") }
          print(
            "PASS Finder service selection, folder, file, multiple, root, outside and no download",
            bridge.isLocal)
          let contents = try await Task.detached { try Data(contentsOf: file) }.value
          let meter = bridge.storage.readActivity
          var reading = meter.snapshot()
          for _ in 0..<40 where reading == nil {
            try await Task.sleep(for: .milliseconds(25))
            reading = meter.snapshot()
          }
          guard let reading, !contents.isEmpty,
            reading.items.contains(where: {
              $0.path == "Leia-me.txt" && $0.bytes >= Int64(contents.count)
            })
          else { throw Failure("Missing data from the mounted volume") }
          let card = SystemReads(name: bridge.storage.profile.name, meter: meter).card(reading)
          try capture(card.frame(width: 324).padding(), bridge.isLocal ? "local-reads" : "network-reads")
          if !bridge.isLocal {
            let jobs = [
              ReadActivity.Preparation(
                path: "Clips/Session.mov", length: 256 << 20, phase: .loading(96 << 20)),
              ReadActivity.Preparation(
                path: "Photos.zip", length: 1 << 30, phase: .verifying(0.67)),
            ]
            let panel = SystemReads(name: "Studio", meter: meter)
            try capture(panel.preparing(jobs).frame(width: 324).padding(), "network-preparing")
          }
          let warning = ReadActivity.Interruption(
            date: Date(), filename: "Relatório da equipe.txt", cause: .changed)
          let notice = SystemReads(
            name: bridge.storage.profile.name, meter: meter, readOnlyDisk: bridge.isLocal
          ).interrupted(warning)
          try capture(
            notice.frame(width: 304).padding(), bridge.isLocal ? "local-failure" : "network-failure")
          print("PASS mounted read activity", bridge.isLocal, contents.count, reading.total.bytes)
        }
      }
      model.pin(ids[1], path: "Exemplos", enabled: true)
      guard model.favorites(ids[1]) == ["Exemplos"], model.favorites(ids[0]).isEmpty
      else { throw Failure("Favorites leaked between profiles") }
      try capture(Panel(model: model), "panel")
      try capture(Panel(model: model).transfers, "transfers")
      var sample = CopyJob(id: ids[0], path: "Backup.zip", control: DownloadControl())
      sample.done = 5 << 20
      sample.total = 32 << 20
      sample.rate.observe(0, at: .now - .seconds(1))
      sample.rate.observe(sample.done)
      model.copies[ids[0]] = sample
      try capture(Panel(model: model).transfers.frame(width: 368), "transfer-progress")
      model.copies[ids[0]] = nil
      let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: tempCopy) }
      guard let source = model.bridges[ids[0]]?.storage else { throw Failure("Missing source") }
      let stats = await source.statistics()
      try capture(
        VolumeHealthView(storage: source, pending: 1, showPending: {}).padding(16).frame(
          width: 368),
        "health")
      try capture(
        S3EstimateView(storage: source, close: {}).padding(16).frame(width: 368), "pricing")
      guard await source.statistics().requests == stats.requests else {
        throw Failure("Diagnostics opened a connection")
      }
      try capture(
        VolumeDetails(
          model: model, summary: model.profiles[0], back: {}, initialActivity: .complete(stats)),
        "volume"
      )
      try capture(
        VolumeDetails(
          model: model, summary: model.profiles[0], back: {},
          initialActivity: .busy(source.transportHealth)), "volume-busy"
      )
      model.invalidateSessions()
      let cold = await source.statistics()
      guard !cold.connected, cold.entries == 0 else { throw Failure("Session reset") }
      await model.reconnect(ids[0])
      let warm = await source.statistics()
      guard warm.entries > 0, model.issues[ids[0]] == nil else { throw Failure("Reconnect") }
      try await model.startCopy(CopyOrigin(model, id: ids[0]), path: "Leia-me.txt", dest: tempCopy)
      for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(50)) }
      guard FileManager.default.fileExists(atPath: tempCopy.path), !model.history.isEmpty else {
        throw Failure("Offline copy failed")
      }
      try FileManager.default.removeItem(at: tempCopy)
      try FileManager.default.createDirectory(at: tempCopy, withIntermediateDirectories: false)
      let preview = try await TransferPreview.load(from: .remote(source, ""), to: .local(tempCopy))
      let filtered = try await preview.matching(action: .create, query: "Leia-me.txt")
      let additions = try await preview.selectAdditions(filtered)
      guard additions.count == 1, additions.bytes < 4096 else { throw Failure("Wrong selection") }
      let reviewed = try await additions.prepare()
      try await model.startAdditions(reviewed)
      guard let copy = model.copies[ids[0]], copy.indicatorPaths == ["Leia-me.txt"] else {
        throw Failure("Missing reviewed copy")
      }
      do {
        try await model.startAdditions(reviewed)
        throw Failure("Busy review accepted", 400)
      } catch let failure as Failure where failure.message == L("Volume ocupado.") {}
      for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(50)) }
      guard try FileManager.default.contentsOfDirectory(atPath: tempCopy.path) == ["Leia-me.txt"],
        try Data(contentsOf: tempCopy.appendingPathComponent("Leia-me.txt")).count
          == additions.bytes
      else { throw Failure("Reviewed copy failed") }
      try FileManager.default.removeItem(at: tempCopy)
      print("PASS filtered additions, busy refusal and transfer indicators")
      #if DEBUG
        try await exerciseCopyQueue(model, source: source, under: tempCopy)
        try FileManager.default.removeItem(at: tempCopy)
      #endif
      if let idle = ProcessInfo.processInfo.environment["MOUNTLY_IDLE"].flatMap(Int.init) {
        print("Ready for measurements")
        try await Task.sleep(for: .seconds(idle))
      }
      let delegate = AppDelegate()
      guard !delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false),
        let first = model.settings, first.isVisible
      else { throw Failure("Reopen should show settings") }
      model.preferences()
      guard !delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true),
        first === model.settings, first.isVisible
      else { throw Failure("Duplicate settings") }
      try capture(Panel(model: model, closePanel: {}), "connections")
      try capture(Preferences(model: model, showFinderSettings: true), "preferences")
      first.close()
      guard NSApp.activationPolicy() == .accessory else {
        throw Failure("Dock icon enabled after opening settings")
      }
      let url = model.mounts[ids[0]]!
      guard model.bridges[ids[0]]?.isLocal == true,
        try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
      else { throw Failure("Expected a local disk") }
      try await Mount.ejectImage(url)
      for _ in 0..<50 where model.mounts[ids[0]] != nil {
        try await Task.sleep(for: .milliseconds(100))
      }
      guard model.mounts[ids[0]] == nil, model.mounts[ids[1]] != nil,
        try await !Mount.isMounted(url)
      else {
        throw Failure("External eject failed")
      }
      guard let demo = model.profiles.first else { throw Failure("Missing profile") }
      var updated = try model.account(for: demo)
      updated.profile.name += " Edit"
      try model.save(updated)
      try model.remove(ids[0])
      try await model.shortcutEject(ids[1])
      guard model.mounts[ids[1]] == nil else { throw Failure("Shortcut failed to eject") }
      guard let alternate = model.profiles.first else { throw Failure("Missing second profile") }
      model.mount(alternate, local: true)
      for _ in 0..<150 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      guard model.bridges[ids[1]]?.isLocal == true else { throw Failure("Local override") }
      await model.remountLocal(ids[1])
      for _ in 0..<150 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      guard model.bridges[ids[1]]?.isLocal == true, model.profiles.first?.localDisk != true else {
        throw Failure("Remount changed the saved preference")
      }
      guard model.favorites(ids[1]) == ["Exemplos"], let root = model.mounts[ids[1]],
        let visible = try await model.bridges[ids[1]]?.favoritePath("Exemplos"),
        try await FavoriteFolders.resolve(visible, under: root).lastPathComponent == "Exemplos"
      else { throw Failure("Missing favorite after remount") }
      model.pin(ids[1], path: "Exemplos", enabled: false)
      guard model.favorites(ids[1]).isEmpty else { throw Failure("Favorite removal failed") }
      await model.eject(ids[1])
      try model.remove(ids[1])
      print(
        "PASS • no Dock icon, two mounts, local disk, external eject, override, remount, settings, edit and remove"
      )
      exit(0)
    } catch {
      // Smoke cases must leave no event observer waiting for a modal response.
      print("FAIL", error)
      for id in ids {
        model.automatic[id]?.pause()
        await model.eject(id)
        try? model.remove(id)
      }
      exit(1)
    }
  }
#endif
