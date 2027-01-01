import MountCore
import SwiftUI
import UniformTypeIdentifiers

extension Manager {
  func canReviewPending(_ id: UUID) -> Bool {
    recoveryJobs[id] == nil && pendingAvailable(id)
  }

  private func pendingAvailable(_ id: UUID) -> Bool {
    working[id] == nil && copies[id] == nil && secondaryCopies[id] == nil
      && transfers[id] == nil && serverJobs[id] == nil
      && profiles.contains { $0.id == id }
  }

  /// Recheck after any panel, then reserve this volume before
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
        if unconfirmed[id] == nil { working[id] = nil }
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

  @discardableResult
  func savePending(
    _ panel: any MountFilePanel, id: UUID, on origin: MountedOrigin? = nil,
    phase: String = L("Salvando cópia local"),
    operation: @escaping @MainActor (URL, LocalCopyFolder) async throws -> Void
  ) -> Task<Void, Never>? {
    guard let profile = profiles.first(where: { $0.id == id }) else { return nil }
    return runRecovery(id, requiresMount: origin != nil) { [self] in
      try origin?.requireMounted(self)
      guard let url = try await chooseURL(panel, for: id), profiles.contains(profile) else {
        return
      }
      try origin?.requireMounted(self)
      guard pendingAvailable(id) else { throw Failure(L("Volume ocupado.")) }
      working[id] = phase
      defer { if working[id] == phase { working[id] = nil } }
      let folder = try await validateCopyDestination(url, freeName: true)
      try Task.checkCancellation()
      guard profiles.contains(profile), working[id] == phase else { return }
      try origin?.requireMounted(self)
      try await operation(url, folder)
    }
  }

  @discardableResult
  func exportWarning(
    _ warning: UUID, id: UUID, choosing selection: (any MountFilePanel)? = nil
  ) -> Task<Void, Never>? {
    guard canReviewPending(id),
      let item = saveWarnings[id]?.items.first(where: { $0.id == warning }),
      let copy = item.recovery, copy.matches(id, path: item.path)
    else { return nil }
    return savePending(selection ?? warningPanel(copy), id: id) { [self] url, folder in
      // A second failed save to the same path replaces the row while
      // the save panel is open. Never switch to the new edit implicitly.
      guard saveWarnings[id]?.items.contains(where: { $0.id == warning }) == true else {
        throw FinderRecovery.changed
      }
      try await RecoveryIO.perform(for: id) {
        try copy.export(to: url, in: folder)
      }
    }
  }

  func warningPanel(_ copy: FinderRecovery) -> NSSavePanel {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = copy.suggestedName
    panel.message =
      copy.receivedSize + "\n" + L("Escolha um nome novo no Mac. A pendência será mantida.")
    return panel
  }

  @discardableResult
  func exportPackage(
    _ record: PendingUpload, id: UUID, choosing selection: (any MountFilePanel)? = nil
  ) -> Task<Void, Never>? {
    guard canReviewPending(id), record.id.deletingLastPathComponent().lastPathComponent == id.uuidString,
      let name = record.packageDestination?.remoteName
    else { return nil }
    return savePending(selection ?? packagePanel(name), id: id) { url, folder in
      try await RecoveryIO.perform(for: id) {
        try record.exportPackage(to: url, in: folder)
      }
    }
  }

  func packagePanel(_ name: String) -> NSSavePanel {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.allowedContentTypes = [.rtfd]
    panel.message = L(
      "Salve o texto e os anexos juntos em um novo documento no Mac. As pendências serão mantidas.")
    return panel
  }

  @discardableResult
  func exportDocument(
    _ record: PendingUpload, id: UUID, choosing selection: (any MountFilePanel)? = nil
  ) -> Task<Void, Never>? {
    guard canReviewPending(id),
      record.id.deletingLastPathComponent().lastPathComponent == id.uuidString,
      let name = record.pairedDocument?.remoteName
    else { return nil }
    return savePending(selection ?? documentPanel(name), id: id) { url, folder in
      try await RecoveryIO.perform(for: id) {
        try record.exportDocument(to: url, in: folder)
      }
    }
  }

  func documentPanel(_ name: String) -> NSSavePanel {
    let panel = NSSavePanel()
    let stem = (name as NSString).deletingPathExtension.replacingOccurrences(of: ".", with: " ")
    let suggested = L("Recuperado") + " - " + stem
    panel.nameFieldStringValue = validComponent(suggested) ? suggested : L("Recuperado")
    panel.message = L(
      "Crie uma pasta local para o documento e o arquivo .appledouble. Em APFS e HFS+, o Mountly restaura as etiquetas reconhecidas. As pendências serão mantidas.")
    return panel
  }

  func export(_ record: PendingUpload, id: UUID) {
    guard canReviewPending(id) else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue =
      record.attributesCopyName ?? (record.documentDestination ?? record.path).remoteName
      ?? L("Recuperado")
    if record.state == "receiving" { panel.nameFieldStringValue += ".partial" }
    savePending(panel, id: id) { [self] url, folder in
      let confirmed = try await RecoveryIO.perform(for: id) {
        try record.export(to: url, in: folder)
      }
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
    savePending(panel, id: id) { [self] destination, folder in
      if try await payload.save(to: destination, in: folder) {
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
