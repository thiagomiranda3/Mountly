import MountCore
import SwiftUI

struct PendingRows: View {
  @ObservedObject var model: Manager
  let id: UUID

  var body: some View {
    ForEach(Journal.pending(id), id: \.self) { folder in
      if let record = try? PendingUpload(folder: folder) {
        let remote = model.bridges[id]?.storage.profile
        let canSend = remote.map(record.matches) == true
        HStack {
          VStack(alignment: .leading) {
            Text(record.path).lineLimit(1).truncationMode(.middle)
            Text(record.description).font(.caption).foregroundStyle(.secondary)
            if let names = record.locations {
              DisclosureGroup(L("Localizar no servidor")) {
                RecoveryLocations(names: names)
              }
            }
            if record.needsReview && (!record.canRecover || (remote != nil && !canSend)) {
              Text(L("Reenvio indisponível. Salve uma cópia local para revisar."))
                .font(.caption).foregroundStyle(.orange)
            }
          }
          Spacer()
          Menu(L("Ações")) {
            Button(L("Salvar cópia")) { model.export(record) }
            if let remote, record.canSavePrevious(using: remote) {
              Button(L("Salvar versão anterior…")) { model.savePrevious(record, id: id) }
                .disabled(model.copies[id] != nil || model.transfers[id] != nil)
            }
            if canSend {
              if record.locations?.issuer != nil {
                Button(L("Inspecionar reserva…")) { model.reviewClaim(record, id: id) }
              }
              Button(L("Enviar com novo nome…")) { model.recover(record, id: id) }
            }
            Button(L("Mover para o Lixo…")) { model.discard(record, id: id) }
              .disabled(model.copies[id] != nil || model.transfers[id] != nil)
          }.fixedSize().disabled(model.working[id] != nil)
        }
      } else {
        VStack(alignment: .leading) {
          Label(
            L("Diário ilegível. Preserve a cópia local."),
            systemImage: "exclamationmark.triangle"
          )
          .font(.caption).foregroundStyle(.orange)
          if let payload = try? RecoveryPayload(folder: folder, profile: id) {
            Text(payload.label).font(.caption).lineLimit(1).truncationMode(.middle)
            Button(L("Salvar dados recuperáveis…")) { model.salvage(payload) }
              .buttonStyle(.link).disabled(model.working[id] != nil || model.transfers[id] != nil)
          }
          Button(L("Mostrar no Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
          }.buttonStyle(.link)
        }
      }
    }
    Button(L("Abrir pasta de recuperação")) { model.pendingFolder(id) }
  }
}

struct RecoveryCenter: View {
  @ObservedObject var model: Manager
  let bridge: Bridge
  let back: () -> Void
  @State private var section = 0
  @State private var activities = false
  @State private var path = ""
  @State private var history: String?
  private var id: UUID { bridge.storage.profile.id }
  private var hasS3: Bool { bridge.storage.profile.kind == .s3 }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Button(L("Atividades por arquivo")) { activities = true }
        .sheet(isPresented: $activities) { FileHistoryView(log: bridge.storage.fileHistory) }
      Picker(L("Recuperação"), selection: $section) {
        Text(L("Pendências") + " (\(model.pending[id] ?? 0))").tag(0)
        if bridge.edits != nil { Text(L("No Mac")).tag(1) }
        if hasS3 { Text(L("Versões no S3")).tag(2) }
      }.pickerStyle(.segmented).labelsHidden()
      if section == 1, let edits = bridge.edits {
        RecoveryList(model: model, session: edits, id: id, back: back)
      } else if section == 2 && hasS3 {
        if let history {
          S3HistoryView(model: model, storage: bridge.storage, initialPath: history) {
            self.history = nil
          }
        } else {
          Text(L("Consulte também arquivos excluídos usando o caminho original."))
            .font(.callout).foregroundStyle(.secondary)
          TextField(L("Caminho relativo do arquivo"), text: $path)
            .textFieldStyle(.roundedBorder).onSubmit { showVersions() }
          Button(L("Consultar versões")) { showVersions() }.disabled(path.isEmpty)
        }
      } else if model.transfers[id] != nil || model.working[id] != nil {
        Text(L("Volume ocupado.")).foregroundStyle(.secondary)
      } else if (model.pending[id] ?? 0) == 0 {
        Label(L("Nenhuma pendência neste volume."), systemImage: "checkmark.circle")
          .foregroundStyle(.secondary)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 12) {
            PendingRows(model: model, id: id)
          }.padding(.trailing, 4)
        }.frame(height: 240)
      }
    }.onAppear {
      model.refreshPending()
      if bridge.edits != nil && (model.pending[id] ?? 0) == 0 { section = 1 }
    }
  }

  private func showVersions() {
    guard !path.isEmpty, (try? pathParts(path).joined(separator: "/")) == path else {
      model.alert = L("Caminho inválido.")
      return
    }
    history = path
  }
}

extension Manager {
  func reviewClaim(_ record: PendingUpload, id: UUID) {
    guard let storage = bridges[id]?.storage, record.matches(storage.profile),
      transfers[id] == nil, working[id] == nil, copies[id] == nil
    else { return }
    working[id] = L("Verificando reserva…")
    Task {
      defer { working[id] = nil }
      do {
        let review = try await storage.reviewClaim(record)
        guard bridges[id]?.storage === storage, transfers[id] == nil, copies[id] == nil else {
          return
        }
        let dialog = NSAlert()
        dialog.alertStyle = .warning
        dialog.messageText = L("Liberar a reserva vazia deste Mac?")
        func status(_ exists: Bool) -> String { exists ? L("Presente") : L("Ausente") }
        dialog.informativeText = [
          record.path, L("Código da conexão") + " · " + review.owner,
          L("Destino") + " · " + status(review.hasOriginal),
          L("Cópia anterior") + " · " + status(review.hasBackup),
          L("Envio temporário") + " · " + status(review.hasTemporary),
          "",
          L(
            "Outro cliente poderá gravar neste caminho. O Mountly remove somente a pasta vazia da reserva. A pendência e as versões do arquivo ficam preservadas."
          ),
        ].joined(separator: "\n")
        dialog.addButton(withTitle: L("Cancelar"))
        dialog.addButton(withTitle: L("Liberar reserva"))
        guard dialog.runModal() == .alertSecondButtonReturn, bridges[id]?.storage === storage,
          transfers[id] == nil, copies[id] == nil
        else { return }
        try await storage.releaseClaim(review)
        remember(L("Reserva liberada.") + " " + record.path)
        alert = L("Reserva liberada.")
      } catch { alert = error.localizedDescription }
    }
  }
}
