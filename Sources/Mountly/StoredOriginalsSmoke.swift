#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor func exerciseEjectedOriginals(_ model: Manager, id: UUID) async throws {
    guard let profile = model.profiles.first(where: { $0.id == id }),
      model.mounts[id] == nil, model.bridges[id] == nil
    else {
      throw Failure("Missing ejected connection")
    }
    let catalog = try await model.readStoredOriginals(profile)
    let page = try await catalog.page(matching: "", limit: 6)
    let results = try await catalog.page(matching: "RELATÓRIO")
    guard catalog.profile == id,
      page.matches == catalog.count, results.matches == 1,
      let initial = results.items.first, initial.path == "Relatório.txt",
      initial.size == 8, !page.items.contains(where: { $0.path == "Local.txt" })
    else { throw Failure("Unexpected ejected originals \(profile.kind)") }
    if profile.kind == .sftp {
      try capture(
        StoredOriginalsView(model: model, summary: profile, initial: (catalog, page), back: {})
          .padding(16).frame(width: 368), "ejected-originals")
      let cancelled = HeldFilePanel()
      guard
        let task = model.saveStoredOriginal(
          initial, from: catalog, profile: profile, choosing: cancelled)
      else { throw Failure("Missing ejected cancellation job") }
      try await cancelled.waitUntilShown()
      model.cancelRecovery(id)
      await task.value
      guard cancelled.cancelled, model.recoveryJobs[id] == nil, model.filePanels[id] == nil else {
        throw Failure("Cancelled recovery retained the disk or file panel")
      }
    }

    let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: base) }
    if profile.kind == .s3, let box = try await model.readIncoming(profile) {
      let received = base.appending(path: "Incoming")
      let panel = HeldFilePanel()
      var completed: URL?
      guard
        let job = model.saveIncoming(
          box, profile: profile, choosing: panel,
          saved: { completed = $0 })
      else { throw Failure("Missing incoming export") }
      try await panel.waitUntilShown()
      panel.finish(received)
      await job.value
      guard completed == received, model.mounts[id] == nil, model.bridges[id] == nil,
        box.count == 2,
        try box.paths.allSatisfy({ path in
          try Data(contentsOf: received.appending(path: path)) == Data("server".utf8)
        })
      else { throw Failure("Unexpected ejected incoming folder") }
      print("PASS S3 incoming export after changing the saved list and ejecting")
    }
    let output = base.appending(path: "recovered")
    let panel = HeldFilePanel()
    var completed: URL?
    guard
      let job = model.saveStoredOriginal(
        initial, from: catalog, profile: profile, choosing: panel, saved: { completed = $0 })
    else { throw Failure("Could not start ejected recovery") }
    try await panel.waitUntilShown()
    panel.finish(output)
    await job.value
    guard completed == output, try Data(contentsOf: output) == Data("original".utf8),
      model.working[id] == nil, model.recoveryJobs[id] == nil, model.mounts[id] == nil,
      model.bridges[id] == nil, model.filePanels[id] == nil
    else { throw Failure("Ejected original did not match the initial bytes \(profile.kind)") }
    let filtered = try await catalog.page(matching: ".TXT", limit: 1)
    let review = try await model.auditStoredOriginals(
      filtered.selection, from: catalog, profile: profile)
    guard filtered.matches == (profile.kind == .sftp ? 3 : 2),
      review.unconfirmed.count == 0, review.verified.count == filtered.matches
    else {
      throw Failure("Unexpected original folder count \(filtered.matches)")
    }
    if profile.kind == .sftp {
      try capture(
        StoredOriginalFolderOffer(catalog: catalog, selection: filtered.selection, choose: {})
          .padding(16).frame(width: 368), "ejected-folder")
    }
    let folder = base.appending(path: "Originals", directoryHint: .isDirectory)
    let picker = HeldFilePanel()
    completed = nil
    guard
      let batch = model.saveStoredFolder(
        review.verified, from: catalog, profile: profile, choosing: picker,
        saved: { completed = $0 })
    else { throw Failure("Could not start ejected original folder") }
    try await picker.waitUntilShown()
    guard
      model.saveStoredOriginal(initial, from: catalog, profile: profile, choosing: HeldFilePanel())
        == nil
    else { throw Failure("Concurrent single recovery during folder picker") }
    picker.finish(folder)
    await batch.value
    var expected = ["Relatório.txt": "original", "Planejamento.txt": "original"]
    if profile.kind == .sftp { expected["backup-drop.txt"] = "before transfer" }
    guard completed == folder, model.working[id] == nil, model.recoveryJobs[id] == nil,
      model.mounts[id] == nil, model.bridges[id] == nil, model.filePanels[id] == nil,
      model.copies[id] == nil,
      Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == Set(expected.keys)
    else { throw Failure("Failed to publish exact ejected folder \(profile.kind)") }
    for (name, value) in expected {
      guard try Data(contentsOf: folder.appending(path: name)) == Data(value.utf8)
      else { throw Failure("Unexpected bytes for ejected original \(name)") }
    }
    print(
      "PASS ejected disk, verified single and cross-page folder after server and draft edits, no remount",
      profile.kind)
  }

  @MainActor func exerciseStoredAudit(_ model: Manager) async throws {
    var profile = Profile()
    profile.name = "Studio"
    profile.kind = .demo
    let id = profile.id
    try model.save(Account(profile))
    guard let summary = model.profiles.first(where: { $0.id == id }) else {
      throw Failure("Missing audit fixture")
    }
    let disk = try await StoredOriginals.auditFixture(profile)
    defer { try? FileManager.default.removeItem(at: disk) }
    let listing = try await model.readStoredOriginals(summary)
    let page = try await listing.page(matching: ".txt", limit: 1)
    let report = try await model.auditStoredOriginals(
      page.selection, from: listing, profile: summary)
    guard page.matches == 15, listing.missing == 1, listing.incomplete == 1,
      report.verified.count == 8, report.unconfirmed.count == 7,
      report.verified.bytes == 56,
      model.working[id] == nil, model.recoveryJobs[id] == nil, model.mounts[id] == nil
    else { throw Failure("Unexpected results of ejected audit") }
    try capture(
      StoredOriginalsView(
        model: model, summary: summary,
        initial: (listing, try await listing.page(matching: "", limit: 6)), back: {}
      ).padding(16).frame(width: 368), "stored-list")
    try capture(
      StoredOriginalAuditView(
        catalog: listing, report: report, recover: { _ in }, repair: { _ in }, save: {}
      )
        .padding(16).frame(width: 368), "stored-check")
    try capture(
      StoredOriginalFolderOffer(
        catalog: listing, selection: report.verified, skipped: report.unconfirmed.count, choose: {}
      ).padding(16).frame(width: 368), "stored-confirm")
    let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: base) }
    let folder = base.appending(path: "Recovered", directoryHint: .isDirectory)
    let picker = HeldFilePanel()
    var saved: URL?
    guard
      let job = model.saveStoredFolder(
        report.verified, from: listing, profile: summary, choosing: picker, saved: { saved = $0 })
    else { throw Failure("Could not request checked subset") }
    try await picker.waitUntilShown()
    do {
      _ = try await model.auditStoredOriginals(page.selection, from: listing, profile: summary)
      throw Failure("Parallel audit with open picker")
    } catch let error as Failure where error.message == L("Volume ocupado.") {}
    picker.finish(folder)
    await job.value
    guard saved == folder, model.mounts[id] == nil, model.working[id] == nil,
      model.copies[id] == nil,
      try FileManager.default.contentsOfDirectory(atPath: folder.path).count
        == report.verified.count,
      try Data(contentsOf: folder.appending(path: "Empty.txt")).isEmpty
    else { throw Failure("Unexpected contents of checked folder") }
    for index in stride(from: 2, through: 14, by: 2) {
      let file = folder.appending(path: "Project-\(index).txt")
      guard try Data(contentsOf: file) == Data(repeating: UInt8(index), count: index)
      else { throw Failure("Unexpected checked file") }
    }
    try await checkWholeFileRecovery(
      model, profile: summary, catalog: listing, report: report, at: base)
    print("PASS ejected audit, 15 matches, 7 unconfirmed, 8 verified copies, no mount")
    try await exerciseTableRepair(model, summary: summary, catalog: listing)
  }

  @MainActor private func exerciseTableRepair(
    _ model: Manager, summary: Summary, catalog: StoredOriginals
  ) async throws {
    let selection = try await catalog.page(matching: ".wav").selection
    let audit = try await model.auditStoredOriginals(selection, from: catalog, profile: summary)
    guard let item = try catalog.page(of: audit.unconfirmed, offset: 0).items.first,
      item.canRecreateTable, item.canTryWholeFile, item.path == "Studio-mix.wav"
    else { throw Failure("Missing table was not distinguished from a damaged table") }
    try capture(
      StoredOriginalAuditView(
        catalog: catalog, report: audit, recover: { _ in }, repair: { _ in }, save: {}
      ).padding(16).frame(width: 335), "stored-missing-table")
    try capture(
      StoredTableOffer(item: item, confirm: {}, cancel: {}).padding(16).frame(width: 335),
      "stored-repair")
    var done = false
    var fraction = -1.0
    guard
      let task = model.recreateStoredTable(
        item, from: catalog, profile: summary, progress: { fraction = $0 },
        finished: { done = true })
    else { throw Failure("Missing repair job") }
    await task.value
    let result = try await model.auditStoredOriginals(selection, from: catalog, profile: summary)
    guard done, fraction == 1, result.unconfirmed.count == 0, result.verified.bytes == item.size,
      model.mounts[summary.id] == nil, model.bridges[summary.id] == nil,
      model.recoveryJobs[summary.id] == nil, model.working[summary.id] == nil
    else { throw Failure("Rebuilt table failed independent audit") }
    print("PASS explicit missing table repair with 1048585 original bytes, no mount")
  }

  @MainActor private func checkWholeFileRecovery(
    _ model: Manager, profile: Summary, catalog: StoredOriginals,
    report: StoredOriginals.Audit, at base: URL
  ) async throws {
    let failed = try catalog.page(of: report.unconfirmed, offset: 0)
    let candidates = failed.items.filter(\.canTryWholeFile)
    let ordinary = try catalog.page(of: report.verified, offset: 0)
    guard candidates.count == 1, let file = candidates.first, file.path == "Project-1.txt",
      !file.canRecreateTable,
      let small = ordinary.items.first,
      model.saveStoredOriginal(
        small, from: catalog, profile: profile, choosing: HeldFilePanel(), recoverWhole: true)
        == nil
    else { throw Failure("Unexpected whole file recovery choices") }
    let panel = HeldFilePanel()
    let destination = base.appending(path: "Recovered.txt")
    var saved: URL?
    var progress: StoredOriginals.FileProgress?
    guard
      let task = model.saveStoredOriginal(
        file, from: catalog, profile: profile, choosing: panel, recoverWhole: true,
        progress: { progress = $0 }, saved: { saved = $0 })
    else { throw Failure("Missing whole file recovery task") }
    try await panel.waitUntilShown()
    panel.finish(destination)
    await task.value
    let after = try await model.auditStoredOriginals(
      report.unconfirmed, from: catalog, profile: profile)
    guard progress == .checkingCopy(1), saved == destination,
      try Data(contentsOf: destination) == Data(repeating: 1, count: 524_301),
      after.verified.count == 0, after.unconfirmed.count == 7,
      model.working[profile.id] == nil, model.recoveryJobs[profile.id] == nil
    else { throw Failure("Whole file result or block table changed") }
    try capture(
      StoredFileMeter(progress: .checkingOriginal(0.62)) {
        Button(L("Cancelar")) {}.controlSize(.small)
      }.padding(16).frame(width: 368), "stored-meter")
    print("PASS explicit whole-file recovery rechecked 524301 bytes, unchanged block table")
  }
#endif
