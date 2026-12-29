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
#endif
