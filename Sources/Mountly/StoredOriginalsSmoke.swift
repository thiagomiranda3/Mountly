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
    guard filtered.matches == (profile.kind == .sftp ? 3 : 2) else {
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
        filtered.selection, from: catalog, profile: profile, choosing: picker,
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
#endif
