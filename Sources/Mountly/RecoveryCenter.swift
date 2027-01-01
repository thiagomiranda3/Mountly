import MountCore
import SwiftUI

struct PendingRows: View {
  @ObservedObject var model: Manager
  let id: UUID

  var body: some View {
    if model.pendingCount(id) == nil && !model.unavailableJournals.contains(id) {
      ProgressView().controlSize(.small).accessibilityLabel(L("Carregando pendências…"))
    } else {
      PendingList(
        model: model, id: id, storage: model.bridges[id]?.storage,
        generation: model.pendingGeneration(id),
        working: model.working[id] != nil || model.recoveryJobs[id] != nil,
        copying: model.copies[id] != nil || model.secondaryCopies[id] != nil,
        uploading: model.transfers[id] != nil
      ).equatable()
    }
  }
}

/// The list depends on the availability of actions, not each progress sample.
private struct PendingList: View, Equatable {
  let model: Manager
  let id: UUID
  let storage: Storage?
  let generation: UInt64
  let working: Bool
  let copying: Bool
  let uploading: Bool

  nonisolated static func == (a: Self, b: Self) -> Bool {
    a.model === b.model && a.id == b.id && a.storage === b.storage
      && a.generation == b.generation && a.working == b.working
      && a.copying == b.copying && a.uploading == b.uploading
  }

  private struct Request: Equatable {
    let id: UUID
    let storage: ObjectIdentifier?
    let generation: UInt64
    let page: Int
  }
  @State private var index = 0
  @State private var loaded: Request?
  @State private var result: PendingPage?
  @State private var failed: Request?

  var body: some View {
    let request = Request(
      id: id, storage: storage.map(ObjectIdentifier.init),
      generation: generation, page: index)
    VStack(alignment: .leading, spacing: 12) {
      if let result, loaded == request {
        if result.total > PendingPage.limit { pageControls(result) }
        LazyVStack(alignment: .leading, spacing: 12) {
          ForEach(result.rows) { row in pendingRow(row) }
        }
        if result.total > PendingPage.limit { pageControls(result) }
      } else if failed == request {
        Label(
          L("Não foi possível ler a pasta de recuperação."), systemImage: "exclamationmark.triangle"
        )
        .font(.caption).foregroundStyle(.orange)
      } else {
        ProgressView().controlSize(.small).accessibilityLabel(L("Carregando pendências…"))
      }
      HStack {
        Button(L("Abrir pasta de recuperação")) { model.pendingFolder(id) }
        Spacer()
        Button {
          model.refreshPending(id)
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .help(L("Atualizar")).accessibilityLabel(L("Atualizar"))
      }
    }.task(id: request) {
      guard loaded != request else { return }
      do {
        let next = try await PendingPage.load(
          id: id, profile: storage?.profile, index: request.page)
        try Task.checkCancellation()
        result = next
        failed = nil
        loaded = request
        #if DEBUG
          PendingMeter.rendered += 1
        #endif
      } catch is CancellationError {
      } catch {
        if !Task.isCancelled {
          failed = request
          #if DEBUG
            PendingMeter.rendered += 1
          #endif
        }
      }
    }
  }

  private func pageControls(_ page: PendingPage) -> some View {
    RecoveryPageControls(
      index: page.index, total: page.total, limit: PendingPage.limit, count: page.rows.count
    ) { index = $0 }
  }

  @ViewBuilder private func pendingRow(_ row: PendingPage.Row) -> some View {
    if let record = row.record {
      HStack {
        VStack(alignment: .leading) {
          let label =
            record.packageDestination ?? record.attributesOfDocument ?? record.documentDestination
            ?? record.path
          Text(verbatim: label).lineLimit(1).truncationMode(.middle)
            .help(Text(verbatim: label))
          Text(record.description).font(.caption).foregroundStyle(.secondary)
          if record.documentDestination != nil {
            Text(verbatim: String(format: L("Arquivo temporário · %@"), record.path))
              .font(.caption).lineLimit(1).truncationMode(.middle)
              .help(Text(verbatim: record.path))
            if record.pairedDocument != nil {
              Text(L("Salve o documento e o arquivo .appledouble juntos em uma nova pasta."))
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            } else if record.attributesOfDocument != nil {
              Text(L("O arquivo .appledouble contém os atributos, sem o texto do documento."))
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            } else {
              Text(L("Salve uma cópia local e confira a versão que ficou no servidor."))
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
          }
          if let destination = record.moveDestination {
            Text(verbatim: String(format: L("Destino proposto · %@"), destination))
              .font(.caption).lineLimit(1).truncationMode(.middle)
              .help(Text(verbatim: destination))
            Text(L("Salve a cópia local antes de conferir os dois nomes no servidor."))
              .font(.caption).fixedSize(horizontal: false, vertical: true)
          }
          if record.possibleEdit && row.canSend {
            Text(
              L(
                "Confira se o documento ainda está aberto. Em Ações, salve uma cópia ou envie com outro nome."
              )
            )
            .font(.caption).fixedSize(horizontal: false, vertical: true)
          }
          if let names = row.names {
            DisclosureGroup(L("Localizar no servidor")) {
              RecoveryLocations(names: names)
            }
          }
          if row.warn {
            Text(L("Reenvio indisponível. Salve uma cópia local para revisar."))
              .font(.caption).foregroundStyle(.orange)
          }
        }
        Spacer()
        Menu(L("Ações")) {
          if record.packageDestination != nil {
            Button(L("Salvar pacote com anexos…")) { model.exportPackage(record, id: id) }
            Button(L("Salvar apenas o texto RTF…")) { model.export(record, id: id) }
          } else if record.pairedDocument != nil {
            Button(L("Salvar documento e atributos…")) { model.exportDocument(record, id: id) }
            Button(L("Salvar apenas o documento…")) { model.export(record, id: id) }
          } else if record.attributesOfDocument != nil {
            Button(L("Salvar atributos…")) { model.export(record, id: id) }
          } else {
            Button(L("Salvar cópia")) { model.export(record, id: id) }
          }
          if row.canSavePrevious {
            Button(L("Salvar versão anterior…")) { model.savePrevious(record, id: id) }
              .disabled(copying || uploading)
          }
          if row.canSend {
            if row.names?.issuer != nil {
              Button(L("Inspecionar reserva…")) { model.reviewClaim(record, id: id) }
            }
            Button(L("Enviar com novo nome…")) { model.recover(record, id: id) }
          }
          if row.canDiscard {
            Button(L("Mover para o Lixo…")) { model.discard(row, id: id) }
          } else {
            Button(L("Mostrar no Finder")) {
              NSWorkspace.shared.activateFileViewerSelecting([row.id])
            }
          }
        }.fixedSize().disabled(working || copying || uploading)
      }
    } else {
      VStack(alignment: .leading) {
        Label(
          L("Diário ilegível. Preserve a cópia local."),
          systemImage: "exclamationmark.triangle"
        )
        .font(.caption).foregroundStyle(.orange)
        if let payload = row.payload {
          Text(payload.label).font(.caption).lineLimit(1).truncationMode(.middle)
          Button(L("Salvar dados recuperáveis…")) { model.salvage(payload, id: id) }
            .buttonStyle(.link).disabled(working || copying || uploading)
        }
        Button(L("Mostrar no Finder")) {
          NSWorkspace.shared.activateFileViewerSelecting([row.id])
        }.buttonStyle(.link)
      }
    }
  }
}

struct RecoveryCenter: View {
  @ObservedObject var model: Manager
  let bridge: Bridge
  let back: () -> Void
  @State private var section = 0
  @State private var choseSection = false
  @State private var activities = false
  @State private var batches = false
  @State private var path = ""
  @State private var history: String?
  private var id: UUID { bridge.storage.profile.id }
  private var hasS3: Bool { bridge.storage.profile.kind == .s3 }

  @ViewBuilder private var historyActions: some View {
    Button(L("Atividades por arquivo")) { activities = true }
    if bridge.storage.profile.kind == .dav || hasS3 {
      Button(L("Renomeações…")) {
        model.showBatchNames(
          id: id, bridge: bridge, directory: "",
          operation: hasS3 ? .renameS3 : .renameDAV, history: true)
      }
      Button(L("Duplicações…")) {
        model.showBatchNames(
          id: id, bridge: bridge, directory: "",
          operation: hasS3 ? .duplicateS3 : .duplicateDAV, history: true)
      }
    }
    if hasS3 { Button(L("Lotes do S3…")) { batches = true } }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ViewThatFits(in: .horizontal) {
        HStack { historyActions }.fixedSize()
        HStack(spacing: 6) { historyActions }.controlSize(.small).fixedSize()
        VStack(alignment: .leading, spacing: 6) { historyActions }
      }
      .sheet(isPresented: $activities) { FileHistoryView(log: bridge.storage.fileHistory) }
      .sheet(isPresented: $batches) {
        S3BatchHistoryView(model: model, storage: bridge.storage).presentationSizing(.fitted)
      }
      Picker(
        L("Recuperação"),
        selection: Binding(
          get: { section },
          set: {
            section = $0
            choseSection = true
          }
        )
      ) {
        Text(L("Pendências") + " (" + (model.pendingCount(id).map(String.init) ?? "—") + ")").tag(0)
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
      } else if model.recoveryJobs[id] != nil {
        HStack {
          if let phase = model.working[id] { Text(phase).font(.caption) }
          CancelRecovery(model: model, id: id)
        }
      } else if model.transfers[id] != nil || model.working[id] != nil {
        Text(L("Volume ocupado.")).foregroundStyle(.secondary)
      } else if model.pendingCount(id) == 0 {
        Label(L("Nenhuma pendência neste volume."), systemImage: "checkmark.circle")
          .foregroundStyle(.secondary)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 12) {
            PendingRows(model: model, id: id)
          }.padding(.trailing, 4)
        }.frame(height: 240)
      }
    }.task(id: ObjectIdentifier(bridge.storage)) {
      model.refreshPending(id)
      await model.waitForPending()
      guard !Task.isCancelled, !choseSection, model.bridges[id] === bridge else { return }
      if bridge.edits != nil && model.pendingCount(id) == 0 { section = 1 }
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
      canReviewPending(id)
    else { return }
    working[id] = L("Verificando reserva…")
    Task {
      defer { working[id] = nil }
      do {
        let review = try await storage.reviewClaim(record)
        guard bridges[id]?.storage === storage, transfers[id] == nil, copies[id] == nil else {
          return
        }
        try storage.checkSession(review.session)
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
