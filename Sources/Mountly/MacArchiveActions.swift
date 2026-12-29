import AppKit
import MountCore
import UniformTypeIdentifiers

extension Manager {
  func saveMacArchive(_ id: UUID, change: EditSession.Change, session: EditSession) {
    func ready() -> Bool {
      working[id] == nil && copies[id] == nil && bridges[id]?.edits === session
    }
    guard ready(), let origin = try? CopyOrigin(self, id: id) else { return }
    let panel = NSSavePanel()
    panel.title = L("Salvar pacote do Mac…")
    panel.message = L(
      "Use um nome novo. O pacote inclui etiquetas e atributos que podem conter informações pessoais."
    )
    panel.directoryURL =
      FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    if let type = UTType(filenameExtension: "aar") { panel.allowedContentTypes = [type] }
    panel.nameFieldStringValue = URL(fileURLWithPath: change.path).lastPathComponent + ".aar"
    Task {
      do {
        try await origin.export(panel, in: self, edits: session, phase: L("Preparando pacote…")) {
          destination, folder in
          let archive = try await session.archive(change)
          try origin.requireAvailable(self, working: L("Preparando pacote…"))
          working[id] = L("Conferindo pacote…")
          try await archive.save(to: destination, in: folder)
          remember(L("Pacote salvo · ") + destination.lastPathComponent)
          NSWorkspace.shared.activateFileViewerSelecting([destination])
        }
      } catch is CancellationError {} catch { alert = error.localizedDescription }
    }
  }

  func sendMacArchive(_ id: UUID, to directory: String) async -> Bool {
    guard let bridge = bridges[id], !bridge.isLocal, bridge.storage.profile.canWrite else {
      return false
    }
    func ready() -> Bool {
      bridges[id] === bridge && working[id] == nil && copies[id] == nil
    }
    guard ready(), let origin = try? CopyOrigin(self, id: id) else { return false }
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    panel.title = L("Enviar pacote do Mac…")
    guard let source = try? await chooseURL(panel, on: origin.mount), ready() else { return false }
    let dialog = NSAlert()
    dialog.messageText = L("Enviar um arquivo com os atributos do Mac?")
    dialog.informativeText =
      source.lastPathComponent + " → " + bridge.storage.profile.name
      + "/" + directory + "\n\n"
      + L(
        "Um novo arquivo .aar incluirá conteúdo, datas, etiquetas e outros atributos que podem conter informações pessoais. Para restaurar, salve uma cópia verificada e abra o pacote no Mac."
      )
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Enviar pacote"))
    guard dialog.runModal() == .alertSecondButtonReturn, ready(),
      (try? origin.requireAvailable(self)) != nil
    else { return false }
    working[id] = L("Preparando pacote…")
    defer {
      working[id] = nil
      refreshPending(id)
    }
    do {
      let archive = try await MacArchive.prepare(source)
      guard bridges[id] === bridge else { return false }
      let path = directory.isEmpty ? archive.name : directory + "/" + archive.name
      working[id] = L("Conferindo pacote…")
      try await sendingEdit(id, path: path, size: archive.size) { report in
        try await bridge.storage.sendArchive(archive, in: directory, progress: report)
      }
      remember(L("Pacote enviado · ") + path)
      return true
    } catch {
      alert = error.localizedDescription
      return false
    }
  }
}
