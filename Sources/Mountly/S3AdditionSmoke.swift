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
    let plan = try await TransferPreview.load(
      from: .local(source), to: .remote(bridge.storage, "Trabalhos"))
    let selected = try await plan.selectS3Additions()
    guard selected.files == 6, selected.folders == 2, selected.markers == 1,
      selected.dotFiles == 1, selected.bytes == 48,
      selected.paths(0..<10).contains("review-panel/Trabalhos/Fotos/Arquivo/")
    else { throw Failure("Unexpected review") }
    try model.validateS3Additions(selected)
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
    try model.startS3Additions(confirmed)
    guard let job = model.copies[id], job.indicatorPaths.count == 8 else {
      throw Failure("Missing active upload")
    }
    job.control.pause()
    do {
      try model.startS3Additions(confirmed)
      throw Failure("Accepted duplicate upload")
    } catch let failure as Failure where failure.message == L("Volume ocupado.") {}
    job.control.resume()
    for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard !model.busy, model.issues[id] == nil,
      model.history.first?.text == L("Envio confirmado") + " · " + profile.name
    else { throw Failure("Unconfirmed S3 transfer \(model.alert ?? "")") }
    if profile.bandwidth == 4096 {
      try await exerciseReviewMeter(model, storage: bridge.storage, root: base)
    }
    let next = try await TransferPreview.load(
      from: .local(source), to: .remote(bridge.storage, "Trabalhos"))
    let later = try await next.selectS3Additions(includingDotFiles: true).prepare()
    await model.eject(id)
    guard model.mounts[id] == nil else { throw Failure("S3 still mounted") }
    do {
      try model.startS3Additions(later)
      throw Failure("Accepted upload on detached S3 volume")
    } catch let error as Failure where error.status == 412 {}
    try model.remove(id)
    print("PASS reviewed S3 upload, pause, busy guard and stale approval")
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
    try model.startS3Additions(ready)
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
