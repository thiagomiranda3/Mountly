import AppKit
import MountCore
import SwiftUI

struct ProfileRecovery: View {
  @ObservedObject var model: Manager
  let problem: String

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      Label(L("Lista de conexões protegida"), systemImage: "exclamationmark.shield")
        .font(.headline).foregroundStyle(.orange)
      Text(problem).font(.callout)
      if !model.canReloadProfiles {
        Text(L("Ejete os volumes e aguarde as transferências.")).font(.caption)
      } else if !model.profileList.canReview && model.profileList.canExport {
        Text(L("Não há uma lista verificada para recuperar automaticamente.")).font(.caption)
      }
      if let job = model.profileRecovery {
        HStack {
          ProgressView().controlSize(.small)
          Button(L("Cancelar")) { job.cancel() }
        }
      } else {
        HStack {
          if model.profileList.canReview {
            Button(L("Revisar e restaurar…")) { start(restoring: true) }
              .buttonStyle(.borderedProminent)
          }
          Button(L("Recarregar")) {
            do { try model.reloadProfiles() } catch { model.alert = error.localizedDescription }
          }
        }.disabled(!model.canReloadProfiles)
        if model.profileList.canExport {
          Button(L("Salvar original…")) { start(restoring: false) }
            .buttonStyle(.link).controlSize(.small)
        }
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
  }

  private func start(restoring: Bool) {
    model.runProfileRecovery { list in
      if restoring {
        try await recover(list)
      } else if try await preserveOriginal(list) != nil {
        model.alert = L("Lista original salva e conferida.")
      }
    }
  }

  private func preserveOriginal(_ list: ProfileList) async throws -> ConnectionRecord
    .ExportedOriginal?
  {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "Mountly-profiles-\(UUID().uuidString.prefix(8)).json"
    panel.message = L(
      "Escolha um arquivo novo em uma pasta local. Ele pode incluir nomes de conexões e não será criptografado."
    )
    return try await model.saveProfileOriginal(list, choosing: panel)
  }

  private func recover(_ list: ProfileList) async throws {
    let reviewed = try await list.review()
    try Task.checkCancellation()
    guard model.profileList === list, model.canReloadProfiles else { throw ProfileList.mismatch }
    let dialog = NSAlert()
    dialog.messageText = L("Revise as conexões recuperadas")
    dialog.informativeText =
      list.canExport
      ? L(
        "O Mountly vai salvar o original antes de restaurar a lista. Nenhum volume será montado agora."
      )
      : L("Esta lista será restaurada sem montar os volumes.")
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 330, height: 110))
    let rows = NSTextView(frame: scroll.contentView.bounds)
    rows.isEditable = false
    rows.isVerticallyResizable = true
    rows.font = .systemFont(ofSize: NSFont.systemFontSize)
    rows.string =
      reviewed.isEmpty
      ? L("A lista recuperada está vazia.")
      : reviewed.map { $0.name + " · " + $0.kind.label }.joined(separator: "\n")
    scroll.documentView = rows
    scroll.hasVerticalScroller = true
    dialog.accessoryView = scroll
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Restaurar lista"))
    guard dialog.runModal() == .alertSecondButtonReturn, model.profileList === list else {
      return
    }
    try Task.checkCancellation()
    var saved: ConnectionRecord.ExportedOriginal?
    if list.canExport {
      guard let copy = try await preserveOriginal(list) else { return }
      saved = copy
    }
    guard model.profileList === list else { throw ProfileList.mismatch }
    try await model.restoreProfiles(reviewed, preserving: saved)
    model.alert = L("Lista de conexões restaurada.")
  }
}

extension Manager {
  func saveProfileOriginal(
    _ list: ProfileList, choosing panel: any MountFilePanel
  ) async throws -> ConnectionRecord.ExportedOriginal? {
    guard profileList === list, list.canExport else { throw ProfileList.mismatch }
    guard let url = try await chooseURL(panel, for: list.recoveryPanelID) else { return nil }
    guard profileList === list else { throw ProfileList.mismatch }
    let directory = try await validateCopyDestination(url, freeName: true)
    guard profileList === list else { throw ProfileList.mismatch }
    let saved = try await list.exportOriginal(to: url, in: directory)
    guard profileList === list else { throw ProfileList.mismatch }
    return saved
  }
}
