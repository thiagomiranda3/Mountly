#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor func exerciseResumeChoice(_ model: Manager) async throws {
    let id = UUID()
    let file = URL(filePath: "/Volumes/Studio SSD/Projects/Video.mov")
    let available = ResumeOffer(
      file: file, state: .file(saved: 64 << 20, total: 96 << 20, tail: 1 << 20))
    let unavailable = ResumeOffer(file: file, state: .unavailable(isFolder: false))
    let folder = file.deletingLastPathComponent().appending(path: "Project.2026")
    let batch = ResumeOffer(file: folder, state: .folder(records: 7999, incomplete: true))
    guard batch.canResume, batch.alternative == "Project.2026 - " + L("nova cópia"),
      !unavailable.canResume
    else { throw Failure("Incorrect batch offer") }
    try capture(ResumeChoiceView(offer: batch) { _ in }, "resume-folder")
    let long = file.deletingLastPathComponent().appending(
      path: String(repeating: "🎬", count: 62) + ".mov")
    let shortened = ResumeOffer(file: long, state: .unavailable(isFolder: false)).alternative
    guard available.alternative == "Video - " + L("nova cópia") + ".mov",
      validComponent(shortened), shortened.hasSuffix(" - " + L("nova cópia") + ".mov")
    else { throw Failure("Invalid alternative filename") }
    try capture(ResumeChoiceView(offer: available) { _ in }, "resume-offer")
    try capture(ResumeChoiceView(offer: unavailable) { _ in }, "resume-unavailable")
    let jobInProgress = CopyJob(
      id: id, path: "Video.mov", control: DownloadControl(),
      phase: .checkingLocal(checked: 18 << 30, saved: 48 << 30))
    let totals = VolumeTransferSummary(copy: jobInProgress, uploads: [:]).progress
    guard totals.completed == 0, totals.total == nil, totals.bytesPerSecond == 0 else {
      throw Failure("Local verification counted as transferred data")
    }
    try capture(
      CopyProgress(model: model, job: jobInProgress).padding().frame(width: 330),
      "resume-local")
    for expected in [ResumeOffer.Answer.resume, .chooseAnotherName, .cancel] {
      let panel = ResumeChoicePanel(expected == .chooseAnotherName ? unavailable : available)
      var ready = false
      panel.onPresentation = { window, respond in
        if let view = window.contentView {
          ready =
            view.frame.width >= 400 && view.frame.height >= 160 && model.filePanels[id] === panel
        }
        if expected == .cancel { window.close() } else { respond(expected) }
        // A late key or cancellation cannot change the first answer.
        respond(.chooseAnotherName)
        panel.cancelPanel()
      }
      let url = try await model.chooseURL(panel, for: id)
      panel.onPresentation = nil
      guard ready, panel.answer == expected, url == (expected == .resume ? file : nil),
        model.filePanels[id] == nil
      else { throw Failure("Incorrect resume answer or panel lifetime \(expected) \(ready)") }
    }
    let interrupted = ResumeChoicePanel(available)
    interrupted.onPresentation = { _, _ in
      withUnsafeCurrentTask { $0?.cancel() }
    }
    let job = Task { @MainActor in try await model.chooseURL(interrupted, for: id) }
    do {
      _ = try await job.value
      throw Failure("Resume prompt ignored cancellation")
    } catch is CancellationError {}
    guard interrupted.answer == .cancel, model.filePanels[id] == nil else {
      throw Failure("Cancelled resume prompt retained the file panel")
    }
    print("PASS resume, alternate filename, window close, late reply and interrupted panel")
  }
#endif
