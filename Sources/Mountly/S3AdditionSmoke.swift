#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor func exerciseReviewedS3(_ model: Manager, profile: Profile) async throws {
    let fm = FileManager.default
    let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = base.appendingPathComponent("Studio")
    try fm.createDirectory(
      at: source.appendingPathComponent("Fotos/Arquivo"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    for name in [
      "Fotos/Ateliê.jpg", "Cartaz.pdf", "Fotos/01.jpg", "Fotos/02.jpg",
      "Resumo.txt", ".rascunho", "existente.txt", "outro.txt",
    ] {
      try Data("from Mac".utf8).write(to: source.appendingPathComponent(name))
    }
    let id = profile.id
    try model.save(Account(profile, secret: "test-only"))
    model.mount(Summary(profile))
    for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard let bridge = model.bridges[id], !bridge.isLocal, model.mounts[id] != nil else {
      throw Failure("S3 preview requires a mounted writable network volume")
    }
    let mounted = try MountedOrigin(model, id: id)
    try await exerciseLocalDrop(model, origin: mounted, storage: bridge.storage, source: source)
    guard model.transferPreview == nil else { throw Failure("Retained drag preview") }
    let plan = try await TransferPreview.load(
      from: .local(source), to: .remote(bridge.storage, "Trabalhos"))
    let selected = try await plan.selectS3Additions()
    guard selected.files == 6, selected.folders == 2, selected.markers == 1,
      selected.dotFiles == 1, selected.bytes == 48,
      selected.paths(0..<10).contains("review-panel/Trabalhos/Fotos/Arquivo/")
    else { throw Failure("Unexpected review") }
    try await model.validateS3Additions(selected)
    let confirmed = try await selected.prepare()
    try capture(
      S3AdditionReviewView(model: model, plan: plan, matching: nil, selection: selected),
      "s3-review")
    try capture(
      S3AdditionReviewView(
        model: model, plan: plan, matching: nil, selection: selected,
        review: confirmed), "s3-confirm")
    guard try await bridge.storage.list("Trabalhos").count == 1 else {
      throw Failure("Prepared without confirmation")
    }
    try await model.startS3Additions(confirmed)
    guard let job = model.copies[id], job.indicatorPaths.count == 8 else {
      throw Failure("Missing active upload")
    }
    job.control.pause()
    do {
      try await model.startS3Additions(confirmed)
      throw Failure("Accepted duplicate upload")
    } catch let failure as Failure where failure.message == L("Volume ocupado.") {}
    job.control.resume()
    for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard !model.busy, model.issues[id] == nil,
      model.history.first?.text == L("Envio confirmado") + " · " + profile.name
    else { throw Failure("Unconfirmed S3 transfer \(model.alert ?? "")") }
    try await exerciseBatchHistory(model, storage: bridge.storage, root: base)
    if profile.bandwidth == 4096 {
      try await exerciseReviewMeter(model, storage: bridge.storage, root: base)
    }
    let vault = try await exerciseMountedVault(model, storage: bridge.storage, base: base)
    let next = try await TransferPreview.load(
      from: .local(source), to: .remote(bridge.storage, "Trabalhos"))
    let later = try await next.selectS3Additions(includingDotFiles: true).prepare()
    await model.eject(id)
    guard model.mounts[id] == nil else { throw Failure("S3 still mounted") }
    do {
      try await model.startS3Additions(later)
      throw Failure("Accepted upload on detached S3 volume")
    } catch let error as Failure where error.status == 412 {}
    do {
      _ = try await model.localSelection([source.appendingPathComponent("Cartaz.pdf")], on: mounted)
      throw Failure("Accepted drop on detached S3 volume")
    } catch let error as Failure where error.status == 412 {}
    if let vault {
      do {
        try await model.sendVault(vault, control: DownloadControl())
        throw Failure("Accepted vault after eject")
      } catch let error as Failure
        where error.message == L("Monte uma conexão S3 de rede com permissão de escrita.")
      {}
    }
    try model.remove(id)
    print("PASS reviewed S3 upload, pause, busy guard and stale approval")
  }

  @MainActor private func exerciseMountedVault(_ model: Manager, storage: Storage, base: URL)
    async throws -> S3VaultUpload?
  {
    guard let binary = ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] else { return nil }
    let profile = storage.profile
    let id = profile.id
    guard model.writableVaultStores.contains(where: { $0.id == id }),
      let token = model.beginVaultOperation()
    else { throw Failure("No S3 vault target") }
    defer { model.finishVaultOperation(token) }
    let plan = try await LocalVault.prepareS3Fixture(
      in: base, storage: storage, tool: URL(filePath: binary))
    guard plan.count == 2, plan.verified.files == 1 else {
      throw Failure("Missing encrypted receipt")
    }
    try capture(LocalVaultPane(model: model, operation: .s3), "vault-s3-connected")
    let control = DownloadControl()
    control.pause()
    let work = Task { try await model.sendVault(plan, control: control) }
    defer { control.cancel() }
    for _ in 0..<100 where model.copies[id] == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard model.copies[id]?.control === control,
      model.copies[id]?.total == plan.bytes, model.working[id] != nil, model.busy
    else { throw Failure("Vault upload not tracked") }
    do {
      try await model.sendVault(plan, control: DownloadControl())
      throw Failure("Accepted two vault uploads")
    } catch let failure as Failure where failure.message == L("Volume ocupado.") {}
    control.resume()
    try await work.value
    guard model.copies[id] == nil, model.working[id] == nil,
      model.history.first?.text == L("Envio confirmado") + " · " + profile.name
    else { throw Failure("Vault upload did not finish") }
    try capture(
      VaultS3Review(
        target: VaultS3Location(profile, prefix: plan.prefix),
        summary: L("1 arquivo"), reference: plan.verified.reference, complete: true
      ).padding(20).frame(width: 444), "vault-s3-done")
    guard let reference = plan.verified.reference else { throw Failure("Missing vault ID") }
    try capture(
      LocalVaultPane(model: model, operation: .verify, checkS3: true), "vault-s3-read-connected")
    let check = try await model.reviewStoredVault(
      id, location: profile.vaultAddress(plan.prefix), reference: reference,
      control: DownloadControl())
    guard check.bytes == plan.bytes, check.count == plan.count, model.working[id] == nil else {
      throw Failure("Wrong metadata in stored vault review")
    }
    let pause = DownloadControl()
    pause.pause()
    let verifying = Task { try await model.verifyStoredVault(check, control: pause) }
    defer { pause.cancel() }
    for _ in 0..<100 where model.copies[id] == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard model.copies[id]?.control === pause, model.copies[id]?.total == plan.bytes else {
      throw Failure("Untracked S3 vault verification")
    }
    do {
      try await model.verifyStoredVault(check, control: DownloadControl())
      throw Failure("Two simultaneous S3 vault checks")
    } catch let failure as Failure where failure.message == L("Volume ocupado.") {}
    pause.resume()
    try await verifying.value
    guard model.copies[id] == nil, model.working[id] == nil,
      model.history.first?.text == L("Cofre conferido no S3") + " · " + profile.name
    else { throw Failure("No S3 vault check result") }
    print(
      "PASS verified stored vault in mounted session, exact size, pause, busy guard and release")
    let saved = base.appending(path: "Downloaded vault", directoryHint: .isDirectory)
    try await model.verifyStoredVault(check, savingTo: saved, control: DownloadControl())
    guard model.copies[id] == nil, model.working[id] == nil,
      model.history.first?.text == L("Cofre salvo e conferido no Mac") + " · " + profile.name,
      FileManager.default.contentsEqual(atPath: saved.path, andPath: plan.local.path)
    else { throw Failure("Wrong vault download or job still active") }
    print("PASS saved vault matches the entire encrypted folder, idle after publication")
    print("PASS mounted S3 vault, paused upload, busy guard, completion and released job")
    return plan
  }

  @MainActor private func exerciseBatchHistory(_ model: Manager, storage: Storage, root: URL)
    async throws
  {
    let id = storage.profile.id
    guard try await S3BatchRecord.history(id).total == 0 else {
      throw Failure("Completed receipt leaked")
    }
    let store = root.appendingPathComponent("StoppedReceipts")
    let local = root.appendingPathComponent("Lote")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
    let names = ["A-Projeto.pdf", "B-Proposta.pdf", "C-Resumo.pdf", "D-Notas.pdf"]
    for name in names {
      try Data("reviewed".utf8).write(to: local.appendingPathComponent(name))
    }
    let preview = try await TransferPreview.load(
      from: .local(local), to: .remote(storage, "Trabalhos"))
    let ready = try await preview.selectS3Additions().prepare()
    let control = DownloadControl()
    do {
      try await ready.send(control: control, recordingAt: store) { done, total in
        if done > 0 && done < total { control.cancel() }
      }
      throw Failure("Cancelled batch reported success")
    } catch is CancellationError {}
    let history = try await S3BatchRecord.history(id, base: store)
    guard history.total == 1, let summary = history.records.first else {
      throw Failure("Missing record")
    }
    let record = try await S3BatchRecord.load(summary, profile: storage.profile, base: store)
    guard record.count == 4, record.confirmed == 1 else { throw Failure("Bad confirmation count") }
    let peer = try Storage(Account(storage.profile, secret: "test-only"))
    let stale = root.appendingPathComponent("other")
    try Data("modified".utf8).write(to: stale)
    try await peer.apply(
      .put(local.appendingPathComponent(names[1]), nil), to: "Trabalhos/" + names[1])
    try await peer.apply(.put(stale, nil), to: "Trabalhos/" + names[2])
    try capture(
      S3BatchHistoryView(model: model, storage: storage, page: history), "s3-batch-list")
    try capture(
      S3BatchDetails(
        model: model, storage: storage, summary: summary, back: {}, reloaded: {},
        record: record
      ).padding(20).frame(width: 580), "s3-batch-review")
    let result = try await record.check(using: storage, session: storage.sessionGeneration)
    guard S3BatchReport.Outcome.allCases.allSatisfy({ result.count($0) == 1 }),
      result.received == 24, result.paths(.unconfirmed, 0..<10) == ["Trabalhos/" + names[1]]
    else { throw Failure("Unconfirmed upload not distinguished") }
    try capture(
      S3BatchDetails(
        model: model, storage: storage, summary: summary, back: {}, reloaded: {},
        record: record, report: result, outcome: .unconfirmed
      )
      .padding(20).frame(width: 580), "s3-batch-results")
    print("PASS stopped S3 batch, distinct peer uploads, four results, no replay")
  }

  /// Exercise the list with no connected server or mounted volume.
  @MainActor func exerciseOfflineS3History(_ model: Manager) async throws {
    var p = Profile()
    p.name = "Studio"
    p.kind = .s3
    p.host = "127.0.0.1"
    p.port = 1
    p.user = "fixture"
    p.allowPlain = true
    p.bucket = "unconnected"
    let storage = try Storage(Account(p, secret: "test-only"))
    let id = p.id
    let requests = storage.transportHealth.requests
    let store = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: store) }
    for _ in 0..<4 {
      let older = store.appendingPathComponent(UUID().uuidString).appendingPathComponent(
        UUID().uuidString)
      try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
    }
    let directory = store.appendingPathComponent(id.uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for _ in 0..<12 {
      try FileManager.default.createDirectory(
        at: directory.appendingPathComponent(UUID().uuidString), withIntermediateDirectories: false)
    }
    let unknown = directory.appendingPathComponent(".unknown")
    try Data("do not discard".utf8).write(to: unknown)
    let first = try await S3BatchRecord.history(id, base: store)
    let last = try await S3BatchRecord.history(id, index: .max, base: store)
    guard first.total == 13, first.records.count == 5,
      first.records.contains(where: { !$0.recognized }),
      last.index == 2, last.first == 11, last.last == 13, last.records.count == 3,
      try Data(contentsOf: unknown) == Data("do not discard".utf8),
      storage.transportHealth.requests == requests
    else { throw Failure("Local S3 history read beyond selected page or missed a record") }
    try capture(S3BatchHistoryView(model: model, storage: storage, page: first), "s3-batch-pages")
    try capture(S3BatchHistoryView(model: model, storage: storage, page: last), "s3-batch-last")
    let removed = UUID()
    let former = store.appendingPathComponent(removed.uuidString).appendingPathComponent(
      UUID().uuidString)
    try FileManager.default.createDirectory(at: former, withIntermediateDirectories: true)
    let archive = try await S3BatchRecord.archive(base: store)
    let profiles = [Summary(p)]
    guard archive.folders.count == 6, let saved = archive.folders.first(where: { $0.id == id }),
      let detached = archive.folders.first(where: { $0.id == removed }),
      try await saved.history().total == first.total,
      let original = try await detached.history().records.first,
      try await detached.locate(original).lastPathComponent == former.lastPathComponent
    else { throw Failure("Offline archives no longer include both profile directories") }
    try capture(
      ReceiptArchiveView(profiles: profiles, source: .publications, archive: archive),
      "s3-batch-archive")
    try capture(
      ReceiptArchiveView(
        profiles: profiles, source: .publications, archive: archive, folderIndex: 1),
      "s3-batch-archive-last")
    try capture(
      ReceiptArchiveView(
        profiles: profiles, source: .publications, archive: archive, folder: saved, page: first),
      "s3-batch-archive-page")
    let groups = ReceiptSection.allCases
    guard Set(groups.map(\.root)).count == groups.count,
      Set(groups.map(\.explanation)).count == groups.count,
      Set(groups.map(\.title)).count == groups.count,
      ReceiptSection.s3Renames.matches(.s3), !ReceiptSection.s3Renames.matches(.dav),
      ReceiptSection.davDuplicates.matches(.dav), !ReceiptSection.davDuplicates.matches(.s3),
      ReceiptSection.publications.matches(.s3), ReceiptSection.duplicates.matches(.s3),
      ReceiptSection.renames.matches(.dav), !ReceiptSection.cloud.matches(.s3),
      !ReceiptSection.renames.matches(.dropbox)
    else { throw Failure("Crossed receipt locations or incorrect labels") }
    try capture(
      ReceiptArchiveView(profiles: profiles, source: .duplicates, archive: archive),
      "s3-duplicate-archive")
    try capture(
      ReceiptArchiveView(profiles: [], source: .renames, archive: archive),
      "dav-rename-archive")
    try capture(
      ReceiptArchiveView(profiles: [], source: .davDuplicates, archive: archive),
      "dav-duplicate-archive")
    try capture(
      ReceiptArchiveView(profiles: [], source: .s3Renames, archive: archive),
      "s3-rename-archive")
    print("PASS S3 archive locates both current and removed profiles without a mount")
    guard storage.transportHealth.requests == 0 else {
      throw Failure("S3 request during rendering")
    }
    print("PASS S3 history first and last page of 13 local entries without traffic")
  }

  @MainActor private func exerciseReviewMeter(_ model: Manager, storage: Storage, root: URL)
    async throws
  {
    let folder = root.appendingPathComponent("Multipart")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let file = folder.appendingPathComponent("Progresso.bin")
    let size: Int64 = (16 << 20) + 5
    try Data(repeating: 67, count: Int(size)).write(to: file)
    let plan = try await TransferPreview.load(
      from: .local(folder), to: .remote(storage, "Trabalhos"))
    let selected = try await plan.selectS3Additions()
    let ready = try await selected.prepare()
    let item = S3ReviewProgress.Item(number: 1, count: 1, prior: 0, name: file.lastPathComponent)
    guard
      let preparing = S3ReviewMeter(
        .file(
          item,
          .preparing(
            .init(
              phase: .checkingSource, bytes: size / 2, total: size))), previous: nil)
    else { throw Failure("Missing source progress") }
    try capture(
      S3AdditionReviewView(
        model: model, plan: plan, matching: nil, selection: selected, meter: preparing),
      "s3-source-progress")
    let id = storage.profile.id
    let initial = model.history.first?.id
    try await model.startS3Additions(ready)
    var sent: Int64 = 0
    var read: Int64 = 0
    var shownSend = false
    var shownRead = false
    for _ in 0..<1200 {
      try await Task.sleep(for: .milliseconds(40))
      guard let job = model.copies[id] else { break }
      guard job.done == 0, job.total == size, model.history.first?.id == initial else {
        throw Failure("Upload marked complete before readback and final checks")
      }
      guard case .file(let step, let upload) = job.reviewMeter else { continue }
      guard step == item, upload.total == size, upload.done >= sent else {
        throw Failure("Progress changed size or moved backwards")
      }
      sent = upload.done
      if let verified = upload.readBack {
        guard sent == size, verified >= read, verified <= size, upload.rate.bytesPerSecond == nil
        else {
          throw Failure("Verification was counted as upload")
        }
        read = verified
        if read > 0, read < size, !shownRead {
          try capture(
            CopyProgress(model: model, job: job).padding().frame(width: 330), "s3-readback")
          shownRead = true
        }
      } else if sent > 0 && sent < size && upload.rate.bytesPerSecond != nil && !shownSend {
        try capture(CopyProgress(model: model, job: job).padding().frame(width: 330), "s3-sending")
        try capture(
          VolumeDetails(
            model: model, summary: Summary(storage.profile), back: {},
            initialActivity: .busy(storage.transportHealth)),
          "volume-sending")
        shownSend = true
      }
    }
    guard shownRead, shownSend, model.copies[id] == nil,
      model.history.first?.id != initial,
      model.history.first?.text == L("Envio confirmado") + " · " + storage.profile.name
    else { throw Failure("Incomplete reviewed progress \(sent), \(read), \(model.alert ?? "")") }
    print("PASS live S3 multipart progress, independent readback, no early confirmation", size)
  }
#endif
