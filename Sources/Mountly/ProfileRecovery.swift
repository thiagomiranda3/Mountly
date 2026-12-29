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
      HStack {
        if model.profileList.canReview {
          Button(L("Revisar e restaurar…")) { recover() }.buttonStyle(.borderedProminent)
        }
        Button(L("Recarregar")) {
          do { try model.reloadProfiles() } catch { model.alert = error.localizedDescription }
        }
      }.disabled(!model.canReloadProfiles)
      if model.profileList.canExport {
        Button(L("Salvar original…")) {
          do {
            if try preserveOriginal() != nil {
              model.alert = L("Lista original salva e conferida.")
            }
          } catch { model.alert = error.localizedDescription }
        }.buttonStyle(.link).controlSize(.small)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
  }

  private func preserveOriginal() throws -> URL? {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "Mountly-profiles-\(UUID().uuidString.prefix(8)).json"
    panel.message = L(
      "Escolha um arquivo novo em uma pasta local. Ele pode incluir nomes de conexões e não será criptografado."
    )
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    try model.profileList.exportOriginal(to: url)
    return url
  }

  private func recover() {
    do {
      let list = model.profileList
      let reviewed = try list.review()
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
      var saved: URL?
      if list.canExport {
        guard let url = try preserveOriginal() else { return }
        saved = url
      }
      guard model.profileList === list else { return }
      try model.restoreProfiles(reviewed, preserving: saved)
      model.alert = L("Lista de conexões restaurada.")
    } catch { model.alert = error.localizedDescription }
  }
}
