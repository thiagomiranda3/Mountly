import Foundation
import MountCore
import SwiftUI

@MainActor final class AutomaticUploads {
  private weak var model: Manager?
  private let id: UUID
  let historyOnly: Bool
  private var stream: DiskEvents?
  private var generation = UUID()
  private var due = [String: ContinuousClock.Instant]()
  private var timer: Task<Void, Never>?
  private var running = false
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

  func start() {
    guard let model, model.automatic[id] === self, !active, !running,
      let point = model.mounts[id], let drafts = model.bridges[id]?.edits?.drafts
    else { return }
    guard historyOnly || Journal.pending(id).isEmpty else {
      pause(L("Resolva as pendências antes de retomar."))
      return
    }
    guard !drafts.needsReview else {
      pause(reviewReason(drafts))
      return
    }
    let token = UUID()
    generation = token
    do {
      stream = try DiskEvents(point, includeAttributes: historyOnly) { [weak self] paths in
        // Persist on the FSEvents queue before starting the debounce timer.
        let batch: Set<String>?
        do {
          try drafts.registerEvents(paths)
          batch = drafts.needsReview ? nil : paths?.writes
        } catch { batch = nil }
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
    due.removeAll()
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
  private func receive(_ paths: Set<String>?) {
    guard active else { return }
    guard let paths else {
      pause(L("Eventos incompletos. Revise as alterações manualmente."))
      return
    }
    let time = ContinuousClock.now + .seconds(3)
    for path in paths { due[path] = time }
    guard due.count <= 512 else {
      pause(L("Muitas alterações. Revise os arquivos manualmente."))
      return
    }
    update()
    schedule()
  }

  // One wake-up for the earliest file, never a polling loop. Later writes
  // postpone that path only. Jobs deferred by a foreground operation are
  // resumed by Manager when that operation finishes.
  func schedule() {
    guard active, !running, timer == nil, !due.isEmpty, let model,
      model.working[id] == nil, model.copies[id] == nil,
      let next = due.values.min()
    else { return }
    timer = Task { [weak self] in
      do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.timer = nil
      await self.sendNext()
    }
  }

  private func sendNext() async {
    guard active, !running, let model, model.automatic[id] === self,
      model.working[id] == nil, model.copies[id] == nil,
      let session = model.bridges[id]?.edits
    else { return }
    guard let (path, time) = due.min(by: { $0.value < $1.value }), time <= .now else {
      schedule()
      return
    }
    guard historyOnly || Journal.pending(id).isEmpty else {
      pause(L("Resolva as pendências antes de retomar."))
      return
    }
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
    do {
      if historyOnly {
        model.working[id] = L("Guardando versão local…")
        if try await session.captureDraft(path) {
          model.remember(L("Versão salva neste Mac") + " · " + path)
        }
        // Retain the event for manual publication, never escalate a local save to an upload.
        return
      }
      let event = session.drafts.paths[path]
      let result = try await session.automaticChange(path)
      guard token == generation, due[path] == nil, model.bridges[id]?.edits === session else {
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
      try await model.sendingEdit(id, path: change.path, size: change.bytes) { report in
        try await session.publish(change, progress: report)
      }
      model.remember(L("Envio automático") + " · " + change.path)
    } catch {
      model.refreshPending()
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
