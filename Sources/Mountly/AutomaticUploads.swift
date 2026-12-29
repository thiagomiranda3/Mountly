import Foundation
import MountCore
import SwiftUI

@MainActor final class AutomaticUploads {
  private weak var model: Manager?
  private let id: UUID
  let historyOnly: Bool
  private var stream: DiskEvents?
  private var generation = UUID()
  private struct Pending {
    let event: UUID
    let deadline: ContinuousClock.Instant
    var observed: Result<EditSession.DraftObservation, Error>?
  }
  private var due = [String: Pending]()
  private var checking: (path: String, task: Task<Void, Never>)?
  private var timer: Task<Void, Never>?
  private var running = false
  private var ejecting = false
  private var active: Bool { stream != nil }
  init(_ model: Manager, id: UUID) {
    self.model = model
    self.id = id
    historyOnly = model.bridges[id]?.storage.profile.historyOnly == true
  }

  private func reviewReason(_ drafts: DraftQueue) -> String {
    drafts.massChanges
      ? L("Muitas alterações em poucos segundos. Confira os caminhos na fila para revisão.")
      : L("Eventos incompletos. Revise as alterações manualmente.")
  }

  private func canPublish() -> Bool {
    if historyOnly { return true }
    do {
      if try Journal.pending(id).isEmpty { return true }
      pause(L("Resolva as pendências antes de retomar."))
    } catch {
      pause(error.localizedDescription)
      model?.refreshPending(id)
    }
    return false
  }

  func start() {
    guard let model, model.automatic[id] === self, !active, !running,
      let point = model.mounts[id], let drafts = model.bridges[id]?.edits?.drafts
    else { return }
    guard canPublish() else { return }
    guard !drafts.needsReview else {
      pause(reviewReason(drafts))
      return
    }
    let token = UUID()
    generation = token
    do {
      stream = try DiskEvents(point, includeAttributes: historyOnly) { [weak self] paths in
        // Persist on the FSEvents queue before starting the debounce timer.
        let batch: [String: UUID]?
        do { batch = try drafts.registerEvents(paths) } catch { batch = nil }
        Task { @MainActor in
          guard let self, self.generation == token else { return }
          self.model?.indicators.changed(self.id)
          if drafts.needsReview {
            self.pause(self.reviewReason(drafts))
          } else if batch?.isEmpty != true {
            self.receive(batch)
          }
        }
      }
      update()
    } catch { pause(error.localizedDescription) }
  }

  func stop() {
    generation = UUID()
    timer?.cancel()
    timer = nil
    stream = nil
    checking?.task.cancel()
    checking = nil
    due.removeAll()
  }
  // Drain an open proof descriptor before asking diskutil to eject. Keep
  // the event stream alive until the result is known, so a refused ejection
  // cannot leave a blind spot for writes.
  func beginEjection() async {
    ejecting = true
    timer?.cancel()
    timer = nil
    if let task = checking?.task {
      task.cancel()
      await task.value
    }
  }

  func endEjection() {
    ejecting = false
    observeNext()
    schedule()
  }

  func sessionChanged() {
    guard !historyOnly, active, running || !due.isEmpty else { return }
    pause(L("A sessão mudou. Confira o servidor antes de retomar o envio."))
  }
  func pause(_ reason: String? = nil) {
    stop()
    model?.automaticStatus[id] = .paused(reason)
    if let reason {
      model?.remember(
        (historyOnly ? L("Histórico local pausado") : L("Envio automático pausado")) + " · "
          + reason)
    }
  }
  private func update() {
    if active && model?.automaticStatus[id] != .watching(due.count) {
      model?.automaticStatus[id] = .watching(due.count)
    }
  }
  private func receive(_ paths: [String: UUID]?) {
    guard active else { return }
    guard let paths else {
      pause(L("Eventos incompletos. Revise as alterações manualmente."))
      return
    }
    guard let drafts = model?.bridges[id]?.edits?.drafts else { return }
    let events = drafts.paths
    let time = ContinuousClock.now + .seconds(3)
    for (path, event) in paths {
      guard events[path] == event, due[path]?.event != event else { continue }
      if checking?.path == path { checking?.task.cancel() }
      due[path] = Pending(event: event, deadline: time)
    }
    guard due.count <= 512 else {
      pause(L("Muitas alterações. Revise os arquivos manualmente."))
      return
    }
    update()
    observeNext()
    schedule()
  }

  // At most one early read per volume. A new event for the same file
  // cancels it. The local history mode never publishes or needs this pass.
  private func observeNext() {
    guard active, !ejecting, !historyOnly, checking == nil, let session = model?.bridges[id]?.edits,
      let (path, item) = due.lazy.filter({ $0.value.observed == nil })
        .min(by: { $0.value.deadline < $1.value.deadline })
    else { return }
    let token = generation
    let task = Task(priority: .utility) { [weak self] in
      let result: Result<EditSession.DraftObservation, Error>
      do {
        result = .success(try await session.observeDraft(path, event: item.event))
      } catch { result = .failure(error) }
      guard let self, self.generation == token else { return }
      self.checking = nil
      if !Task.isCancelled, self.due[path]?.event == item.event {
        self.due[path]?.observed = result
      }
      self.observeNext()
      self.schedule()
    }
    checking = (path, task)
  }

  private var nextReady: (key: String, value: Pending)? {
    due.lazy.filter { self.historyOnly || $0.value.observed != nil }
      .min { $0.value.deadline < $1.value.deadline }
  }

  // One wake-up for the earliest file, never a polling loop. Later writes
  // postpone that path only. Jobs deferred by a foreground operation are
  // resumed by Manager when that operation finishes.
  func schedule() {
    guard active, !ejecting, !running, timer == nil, !due.isEmpty, let model,
      model.working[id] == nil, model.copies[id] == nil,
      let next = nextReady?.value.deadline
    else { return }
    timer = Task { [weak self] in
      do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.timer = nil
      await self.sendNext()
    }
  }

  private func sendNext() async {
    guard active, !ejecting, !running, let model, model.automatic[id] === self,
      model.working[id] == nil, model.copies[id] == nil,
      let session = model.bridges[id]?.edits
    else { return }
    guard let (path, queued) = nextReady, queued.deadline <= .now else {
      schedule()
      return
    }
    guard canPublish() else { return }
    guard !session.drafts.needsReview else {
      pause(reviewReason(session.drafts))
      return
    }
    running = true
    due[path] = nil
    let token = generation
    model.working[id] = L("Verificando edição…")
    defer {
      running = false
      model.working[id] = nil
      if model.automatic[id] === self {
        update()
        schedule()
      }
    }
    var publishing = false
    do {
      if historyOnly {
        model.working[id] = L("Guardando versão local…")
        if try await session.captureDraft(path) {
          model.remember(L("Versão salva neste Mac") + " · " + path)
        }
        // Retain the event for manual publication, never escalate a local save to an upload.
        return
      }
      let event = queued.event
      guard session.drafts.paths[path] == event else { return }
      guard let observed = try queued.observed?.get() else {
        throw Failure(L("Eventos incompletos. Revise as alterações manualmente."))
      }
      let result = try await session.automaticChange(path, observed: observed)
      guard token == generation, due[path] == nil, model.bridges[id]?.edits === session,
        session.drafts.paths[path] == event else {
        return
      }
      guard !session.drafts.needsReview else {
        pause(reviewReason(session.drafts))
        return
      }
      guard let change = result else {
        try session.drafts.confirmed(path, event: event)
        model.indicators.changed(id)
        return
      }
      model.working[id] = L("Enviando…")
      publishing = true
      try await model.sendingEdit(id, path: change.path, size: change.bytes) { report in
        try await session.publish(change, progress: report)
      }
      model.remember(L("Envio automático") + " · " + change.path)
    } catch {
      // A newer event owns this path. Ignore the superseded observation
      // only while nothing has been staged or sent.
      if !historyOnly, !publishing, !session.drafts.needsReview,
        session.drafts.paths[path] != queued.event { return }
      model.refreshPending(id)
      guard token == generation, model.automatic[id] === self else { return }
      pause(error.localizedDescription)
      model.notify(
        "Mountly",
        historyOnly
          ? L("Histórico local pausado") : L("Envio automático pausado. Revise as alterações."))
    }
  }
}

enum UploadStatus: Equatable {
  case watching(Int)
  case paused(String?)
}

struct AutomaticControls: View {
  @ObservedObject var model: Manager
  let id: UUID
  var body: some View {
    if let state = model.automaticStatus[id] {
      let local = model.automatic[id]?.historyOnly == true
      switch state {
      case .watching(let count):
        HStack {
          Label(
            (local ? L("Histórico local") : L("Envio automático"))
              + (count == 0 ? "" : " (\(count))"),
            systemImage: local ? "clock.arrow.circlepath" : "arrow.triangle.2.circlepath"
          ).foregroundStyle(.teal)
          Spacer()
          Button(L("Pausar")) { model.automatic[id]?.pause() }
        }
      case .paused(let reason):
        VStack(alignment: .leading, spacing: 3) {
          HStack {
            Label(
              local ? L("Histórico local pausado") : L("Envio automático pausado"),
              systemImage: "pause.circle"
            ).foregroundStyle(
              .orange)
            Spacer()
            Button(L("Retomar")) { model.automatic[id]?.start() }
          }
          if let reason { Text(reason).fixedSize(horizontal: false, vertical: true) }
        }
      }
    }
  }
}
