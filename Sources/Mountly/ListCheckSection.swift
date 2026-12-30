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
    case .skippedNetwork:
      Text(L("Consulta ignorada. A rede está indisponível ou tem restrição de dados."))
        .foregroundStyle(.secondary)
    case .skippedBusy:
      Text(L("Consulta interrompida ou sem conexão livre. Confira a lista manualmente."))
        .foregroundStyle(.secondary)
    case .incomplete:
      Text(L("Conferência incompleta. Confira a lista e a conexão."))
        .foregroundStyle(.orange)
    case .finished(let name, let summary):
      VStack(alignment: .leading, spacing: 4) {
        if current?.name != name {
          Text(verbatim: name).fontWeight(.medium).lineLimit(2).truncationMode(.middle).help(name)
        }
        LabeledContent(
          L("Última conferência"),
          value: summary.completedAt.formatted(date: .numeric, time: .shortened))
        LabeledContent(L("Diferenças nos metadados"), value: summary.differences.formatted())
        if summary.uncertain > 0 {
          LabeledContent(L("Versão incerta"), value: summary.uncertain.formatted())
            .foregroundStyle(.orange)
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
    } else if let current, scope == .off || scope == .saved(current.reference) {
      Toggle(
        L("Conferir esta lista ao montar e reconectar"),
        isOn: Binding(
          get: { model.mountCheck(id) == .saved(current.reference) },
          set: { model.setMountCheck(id, to: $0 ? .saved(current.reference) : .off) }
        )
      )
      .toggleStyle(.checkbox)
    } else if case .saved(let reference) = scope {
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
          let origin = try MountedOrigin(model, id: id)
          guard origin.bridge?.edits === session else {
            throw Failure(L("Monte o volume primeiro."))
          }
          let (item, paths) = try await session.openOfflineSelection(reference)
          try origin.requireMounted(model)
          guard self.opening == opening, model.mountCheck(id) == scope else { return }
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
        if case .saved = scope { result }
        if scope == .off || (scope.usesList && scope != .invalid) {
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
