import MountCore
import SwiftUI

extension Manager {
  func canReviewPending(_ id: UUID) -> Bool {
    working[id] == nil && copies[id] == nil && secondaryCopies[id] == nil
      && transfers[id] == nil && serverJobs[id] == nil
      && profiles.contains { $0.id == id }
  }

  /// Recheck after any modal panel, then reserve this volume before
  /// yielding the main actor. Other volumes keep making progress.
  @discardableResult
  func runPendingAction(
    _ id: UUID, status: String, refresh: Bool = false,
    operation: @escaping @MainActor () async throws -> Void
  ) -> Task<Void, Never>? {
    guard canReviewPending(id) else { return nil }
    working[id] = status
    return Task {
      defer {
        if refresh { refreshPending(id) }
        working[id] = nil
      }
      do {
        try Task.checkCancellation()
        try await operation()
      } catch is CancellationError {
      } catch { alert = error.localizedDescription }
    }
  }

  func discard(_ row: PendingPage.Row, id: UUID) {
    guard canReviewPending(id), let record = row.record, row.canDiscard else { return }
    let dialog = NSAlert()
    dialog.messageText = L("Mover esta pendência para o Lixo?")
    dialog.informativeText = L("Verifique se você já salvou o conteúdo de ") + record.path + "."
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Mover para o Lixo"))
    guard dialog.runModal() == .alertSecondButtonReturn else { return }
    runPendingAction(id, status: L("Verificando pendência…"), refresh: true) {
      try await row.trash(profile: id)
    }
  }

  func export(_ record: PendingUpload, id: UUID) {
    guard canReviewPending(id) else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = record.path.remoteName ?? L("Recuperado")
    if record.state == "receiving" { panel.nameFieldStringValue += ".partial" }
    guard panel.runModal() == .OK, let url = panel.url else { return }
    runPendingAction(id, status: L("Salvando cópia local")) { [self] in
      try await checkRecoveryDestination(url)
      let confirmed = try await RecoveryIO.perform { try record.export(to: url) }
      if !confirmed {
        alert = L("Cópia salva para revisão. A pendência está incompleta ou diverge do registro.")
      }
    }
  }

  func salvage(_ payload: RecoveryPayload, id: UUID) {
    guard canReviewPending(id) else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = (payload.name ?? L("Recuperado")) + ".partial"
    panel.message = L(
      "Salve em um local novo. Os dados podem estar incompletos. Nada será enviado ou removido.")
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    runPendingAction(id, status: L("Salvando cópia local")) { [self] in
      try await checkRecoveryDestination(destination)
      if try await payload.save(to: destination) {
        alert = L(
          "A cópia corresponde aos bytes preparados. Não foi possível confirmar o envio pelo diário."
        )
      } else {
        alert = L("Cópia salva para revisão. A pendência está incompleta ou diverge do registro.")
      }
    }
  }

  func pendingFolder(_ id: UUID) {
    let folder = Journal.root.appendingPathComponent(id.uuidString, isDirectory: true)
    Task {
      let accessible = await Journal.canOpenFolder(id)
      guard profiles.contains(where: { $0.id == id }) else { return }
      if accessible {
        do {
          _ = try await NSWorkspace.shared.open(folder, configuration: .init())
          return
        } catch {
          // Finder may still be able to show the enclosing directory.
        }
      }
      NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
  }
}
