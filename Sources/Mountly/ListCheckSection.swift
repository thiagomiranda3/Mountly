import MountCore
import SwiftUI

/// A static summary of the last automatic check on this mount. Opening
/// the list validates the saved paths locally. A new comparison is explicit.
struct ListCheckSection: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  let current: SavedOfflineSelection?
  let use: (SavedOfflineSelection, Set<String>) -> Void
  @State private var opening: UUID?
  @State private var error: String?

  @ViewBuilder private var result: some View {
    switch model.listChecks[id] {
    case .checking:
      HStack {
        ProgressView().controlSize(.small)
        Text(L("Conferindo a lista…"))
        Spacer()
        Button(L("Cancelar")) { model.yieldListCheck(id) }
      }
    case .downloading(let files, let bytes):
      ListDownloadNotice(files: files, bytes: bytes) { model.yieldListCheck(id) }
    case .skippedNetwork:
      Text(L("Consulta ignorada. A rede está indisponível ou tem restrição de dados."))
        .foregroundStyle(.secondary)
    case .skippedBusy:
      Text(L("Consulta interrompida ou sem conexão livre. Confira a lista manualmente."))
        .foregroundStyle(.secondary)
    case .incomplete:
      Text(L("Conferência incompleta. Confira a lista e a conexão."))
        .foregroundStyle(.orange)
    case .finished(let item, let summary):
      VStack(alignment: .leading, spacing: 4) {
        if current?.reference != item.reference {
          Text(verbatim: item.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle).help(
            item.name)
        }
        LabeledContent(
          L("Última conferência"),
          value: summary.completedAt.formatted(date: .numeric, time: .shortened))
        LabeledContent(L("Diferenças nos metadados"), value: summary.differences.formatted())
        if summary.uncertain > 0 {
          LabeledContent(L("Versão incerta"), value: summary.uncertain.formatted())
            .foregroundStyle(.orange)
        }
        switch summary.preparation {
        case .prepared(let files, let bytes):
          Label(
            L("Originais baixados") + " · " + ListDownloadNotice.size(files, bytes),
            systemImage: "checkmark.circle"
          ).foregroundStyle(.teal)
        case .waitingForReview:
          Text(L("Há versões recebidas neste Mac. Revise a pasta antes de receber outras."))
            .foregroundStyle(.orange)
        case .unchanged:
          Text(L("Nenhuma versão diferente para receber.")).foregroundStyle(.secondary)
        case .received(let files, let bytes):
          Label(
            L("Versões recebidas") + " · " + ListDownloadNotice.size(files, bytes),
            systemImage: "tray.and.arrow.down"
          ).foregroundStyle(.teal)
        case .present:
          Label(L("Nenhum original para baixar"), systemImage: "checkmark.circle")
            .foregroundStyle(.secondary)
        case .overLimit:
          Text(L("A lista excede o limite automático. Para continuar, use a preparação manual."))
            .foregroundStyle(.orange)
        case .lowSpace:
          Text(L("Não foi possível reservar 256 MiB livres após o download."))
            .foregroundStyle(.orange)
        case .review:
          Text(
            model.mountCheck(id).download == .incoming
              ? L("Mudança não confirmada. Confira as versões manualmente.")
              : L("Revise as versões antes de baixar os originais.")
          )
            .foregroundStyle(.orange)
        case nil: EmptyView()
        }
      }.monospacedDigit()
    case nil: EmptyView()
    }
  }

  @ViewBuilder private func controls(_ scope: MountCheck) -> some View {
    if scope == .invalid {
      Text(L("Preferência ilegível. Desative a conferência e escolha a lista novamente."))
        .foregroundStyle(.orange)
      Button(L("Desativar conferência")) { model.setMountCheck(id, to: .off) }
    } else if let current, scope == .off || scope.reference == current.reference {
      Toggle(
        L("Conferir esta lista ao montar e reconectar"),
        isOn: Binding(
          get: { model.mountCheck(id).reference == current.reference },
          set: { model.setMountCheck(id, to: $0 ? .saved(current.reference) : .off) }
        )
      )
      .toggleStyle(.checkbox)
      if scope.reference == current.reference,
        model.bridges[id]?.storage.profile.kind.web == true
      {
        Toggle(
          L("Baixar também os originais que faltam"),
          isOn: Binding(
            get: { model.mountCheck(id) == .prepare(current.reference) },
            set: {
              model.setMountCheck(
                id, to: $0 ? .prepare(current.reference) : .saved(current.reference))
            }
          )
        )
        .toggleStyle(.checkbox)
        .disabled(scope.download == .incoming)
        .padding(.leading, 18)
        Toggle(
          L("Receber versões alteradas em separado"),
          isOn: Binding(
            get: { model.mountCheck(id) == .incoming(current.reference) },
            set: {
              model.setMountCheck(
                id, to: $0 ? .incoming(current.reference) : .saved(current.reference))
            }
          )
        )
        .toggleStyle(.checkbox)
        .disabled(scope.download == .missingOriginals)
        .padding(.leading, 18)
      }
    } else if let reference = scope.reference {
      Label(L("Lista com conferência automática"), systemImage: "bookmark.fill").fontWeight(.medium)
      HStack {
        Button(L("Abrir lista")) {
          error = nil
          opening = UUID()
        }.disabled(opening != nil)
        Button(L("Desativar conferência")) {
          opening = nil
          error = nil
          model.setMountCheck(id, to: .off)
        }
        if opening != nil { ProgressView().controlSize(.small) }
      }
      .task(id: opening) { [opening] in
        guard let opening else { return }
        defer { if self.opening == opening { self.opening = nil } }
        do {
          let (item, paths) = try await model.openCheckedList(reference, id: id, session: session)
          guard self.opening == opening else { return }
          use(item, paths)
        } catch {
          if self.opening == opening && !Task.isCancelled {
            self.error = error.localizedDescription
          }
        }
      }
      .onDisappear {
        opening = nil
        error = nil
      }
      if let error { Text(error).foregroundStyle(.orange) }
    } else if current != nil && scope == .full {
      Text(L("Para conferir só esta lista, desative a comparação automática no painel Servidor."))
        .foregroundStyle(.secondary)
    }
  }

  var body: some View {
    let scope = model.mountCheck(id)
    if current != nil || scope.usesList {
      VStack(alignment: .leading, spacing: 6) {
        controls(scope)
        if scope.reference != nil { result }
        if scope.download == .incoming {
          Text(
            L(
              "Guarda um lote por disco, sem alterar originais ou rascunhos. Até 128 arquivos e 32 MiB. Duas leituras usam até 64 MiB por conexão."
            )
          )
          .foregroundStyle(.secondary)
          Text(L("Para salvar as versões recebidas, clique com o botão direito na conexão."))
            .foregroundStyle(.secondary)
        } else if scope.downloads {
          Text(
            L(
              "Até 128 arquivos e 64 MiB por conexão, em rede sem restrições. Só baixa versões confirmadas. Preserva originais e rascunhos."
            )
          )
          .foregroundStyle(.secondary)
        } else if scope == .off || scope.reference != nil {
          Text(
            L(
              "Consulta apenas metadados uma vez por conexão. Não baixa arquivos nem altera rascunhos."
            )
          )
          .foregroundStyle(.secondary)
        }
      }
      .font(.caption)
      .controlSize(.small)
    }
  }
}
