#if DEBUG
  import MountCore
  import SwiftUI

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
        sample: .reading(number: 82, path: "2026/IMG-81.png", bytes: 2_654_208)),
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

  @MainActor func exerciseMenuFixtures(_ model: Manager, ids: inout [UUID], env: [String: String])
    async throws
  {
    if env["MOUNTLY_RESUME_UI"] == "1" {
      try await exerciseResumeChoice(model)
      exit(0)
    }
    if env["MOUNTLY_STORED_AUDIT_TEST"] == "1" {
      try await exerciseStoredAudit(model)
      exit(0)
    }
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
      let secondPath = "Outtakes/Original.bin"
      model.changed(
        p.id, UploadEvent(id: UUID(), path: secondPath, stage: .refused(L("Destino modificado."))))
      guard let readWarning = model.saveWarnings[p.id]?.items.last,
        model.saveWarnings[p.id]?.items.map(\.path) == [secondPath, path]
      else {
        throw Failure("Missing independent save warnings")
      }
      try capture(
        SaveWarningList(model: model, selected: p.id).padding(16).frame(width: 368),
        "upload-warnings")
      let overlapping = UUID()
      model.changed(p.id, UploadEvent(id: overlapping, path: path, stage: .receiving))
      model.changed(p.id, UploadEvent(id: UUID(), path: path, stage: .refused(reason)))
      model.dismissSaveWarning(p.id, warning: readWarning.id)
      model.changed(p.id, UploadEvent(id: overlapping, path: path, stage: .confirmed))
      guard model.saveWarnings[p.id]?.items.count == 2 else {
        throw Failure("A stale confirmation or dismissal hid a newer failure")
      }
      // Delayed events, including receipts from an older mount, have
      // no authority over a failure for a different request or path.
      model.changed(p.id, UploadEvent(id: UUID(), path: path, stage: .confirmed))
      let wrongFile = UUID()
      model.changed(p.id, UploadEvent(id: wrongFile, path: "Third.bin", stage: .receiving))
      model.changed(p.id, UploadEvent(id: wrongFile, path: path, stage: .confirmed))
      guard model.saveWarnings[p.id]?.items.count == 2 else {
        throw Failure("An unmatched receipt cleared the warning")
      }
      func confirm(_ name: String, provisional: Bool = false) {
        let retry = UUID()
        model.changed(p.id, UploadEvent(id: retry, path: name, stage: .receiving))
        model.changed(
          p.id, UploadEvent(id: retry, path: name, stage: .confirmed, provisional: provisional))
      }
      confirm(secondPath)
      guard model.issues[p.id] == issue, model.menuNeedsAttention else {
        throw Failure("A second file hid the first refusal")
      }
      confirm("Other.bin")
      guard model.issues[p.id] == issue else { throw Failure("Cleared an unrelated warning") }
      confirm(path, provisional: true)
      guard model.issues[p.id] == issue, model.menuNeedsAttention else {
        throw Failure("Finder's empty file cleared a save warning")
      }
      confirm(path)
      guard model.issues[p.id] == nil else { throw Failure("Stale refusal") }
      for (size, label) in [(Int64(1), L(" byte no servidor · ")), (131073, L(" bytes no servidor · "))] {
        model.changed(
          p.id, UploadEvent(id: UUID(), path: path, stage: .confirmed, confirmedBytes: size))
        guard model.history.first?.text == size.formatted() + label + "Original.bin"
        else { throw Failure("Missing exact server byte count") }
      }
      try capture(Panel(model: model).transfers.frame(width: 368), "upload-counts")
      let event = UUID()
      model.changed(p.id, UploadEvent(id: event, path: path, stage: .receiving))
      try exercisePreparation(model, p.id, event, path)
      model.changed(p.id, UploadEvent(id: event, path: path, stage: .failed(reason)))
      model.changed(
        p.id, UploadEvent(id: event, path: path, stage: .progress(.sending(64, 64))))
      guard let saved = model.issues[p.id], !saved.contains(advice),
        saved.contains(
          L("A cópia pode estar incompleta. Mantenha o original e confira as pendências.")),
        model.transfers[p.id] == nil, model.uploads[p.id]?.isEmpty == true
      else { throw Failure("Incorrect pending warning") }
      model.changed(
        p.id,
        UploadEvent(
          id: UUID(), path: path, stage: .failed(reason),
          localCopyVerified: true))
      let verified = L("O Mac guardou uma cópia verificada. Abra “Ver pendências” para salvá-la.")
      guard model.issues[p.id]?.contains(verified) == true else {
        throw Failure("Missing access to a verified recovery")
      }
      let folder = UploadEvent(
        id: UUID(), path: "(A Document Being Saved By Example)",
        stage: .saveFolderFailed(L("A pasta mudou.")))
      model.changed(p.id, folder)
      let attributes = UploadEvent(
        id: UUID(), path: path, stage: .saveAttributesFailed(L("A pasta mudou.")))
      model.changed(p.id, attributes)
      guard model.issues[p.id]?.contains(verified) == true else {
        throw Failure("A cleanup warning concealed the verified edit")
      }
      await model.waitForPending()
      model.applyPending([.init(p.id, 1)])
      confirm(path)
      guard model.issues[p.id] == nil, model.menuNeedsAttention else {
        throw Failure("A confirmed save concealed another local recovery")
      }
      model.changed(p.id, UploadEvent(id: UUID(), path: secondPath, stage: .refused(reason)))
      guard let last = model.saveWarnings[p.id]?.items.first else {
        throw Failure("Missing warning to review")
      }
      model.dismissSaveWarning(p.id, warning: last.id)
      guard model.saveWarnings[p.id] == nil, model.issues[p.id] == nil,
        model.pending[p.id] == 1, model.menuNeedsAttention
      else {
        throw Failure("Dismissing a warning disturbed recovery or left an old issue")
      }
      print("PASS two save warnings, late confirmation, dismissal and pending recovery")
      model.applyPending([.init(p.id, nil)])
      guard model.menuNeedsAttention else { throw Failure("Unavailable recovery hidden") }
      model.applyPending([.init(p.id, 0)])
      guard !model.menuNeedsAttention else { throw Failure("Stale recovery badge") }
      let stale = UploadEvent(
        id: UUID(), path: path,
        stage: .retentionReview(
          L("Confirme a versão no painel Arquivos antes de mover para a lixeira.")))
      model.changed(p.id, UploadEvent(id: stale.id, path: path, stage: .retaining))
      model.changed(p.id, stale)
      model.changed(p.id, UploadEvent(id: UUID(), path: path, stage: .refused(reason)))
      model.changed(p.id, UploadEvent(id: UUID(), path: secondPath, stage: .deletionBlocked))
      model.changed(p.id, UploadEvent(id: UUID(), path: path, stage: .retentionFailed(reason)))
      guard let mixed = model.saveWarnings[p.id], mixed.items.count == 4,
        mixed.title == L("Avisos de arquivos") + " (4)",
        mixed.items.last?.issue.contains(
          L("Se estiver colando um arquivo, escolha “Manter Ambos” ou use outro nome.")) == true,
        mixed.items.first?.issue.contains(
          L("Exclusão não confirmada. Confira a origem e a lixeira.")) == true,
        model.uploads[p.id]?.isEmpty != false
      else { throw Failure("Missing file review or ambiguous deletion") }
      try capture(
        SaveWarningList(model: model, selected: p.id).padding(16).frame(width: 368),
        "file-warnings")
      confirm(path)
      guard let reviews = model.saveWarnings[p.id],
        reviews.items.map(\.operation) == [.removal, .removalReview, .removalReview],
        model.menuNeedsAttention
      else { throw Failure("A successful upload hid an unrelated operation") }
      for warning in reviews.items {
        model.dismissSaveWarning(p.id, warning: warning.id)
      }
      guard !model.menuNeedsAttention else { throw Failure("Stale file warning") }
      print("PASS independent Finder conflict, deletion, recovery and upload warnings")
      model.changed(p.id, folder)
      guard model.issues[p.id]?.contains(
        L("O documento foi salvo. Confira a pasta temporária no servidor.")) == true
      else { throw Failure("Missing folder review after confirmed save") }
      model.changed(p.id, attributes)
      guard model.issues[p.id]?.contains(
        L("Não foi possível confirmar as etiquetas. Confira o documento e os atributos de cada versão.")) == true
      else { throw Failure("Missing attribute review after a conflict") }
      try await exerciseWarningRecovery(model, profile: p)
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
      for document in [false, true] { try await PendingMeter.recoverGroup(model, document: document) }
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
      try await BatchNameProbe.run(
        model, port: port, s3Prefix: env["MOUNTLY_DUPLICATE_UI_PREFIX"])
      exit(0)
    }
    if let value = env["MOUNTLY_GOOGLE_COPY_UI"], let port = UInt16(value), port > 0 {
      try await GoogleDriveCopyProbe.exercise(model, port: port)
      exit(0)
    }
    if let value = env["MOUNTLY_ONEDRIVE_COPY_UI"], let port = UInt16(value), port > 0 {
      try await OneDriveCopyProbe.exercise(model, port: port)
      exit(0)
    }
    if let value = env["MOUNTLY_DROPBOX_COPY_UI"], let port = UInt16(value), port > 0 {
      try await DropboxCopyProbe.exercise(model, port: port)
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
  }
#endif
