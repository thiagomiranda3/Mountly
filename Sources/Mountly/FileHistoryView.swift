import MountCore
import SwiftUI

extension FileHistory.Action {
  var title: String {
    switch self {
    case .upload: L("Envio")
    case .download: L("Cópia verificada")
    case .draft: L("Rascunho")
    case .export: L("Exportação local")
    case .copy: L("Cópia no servidor")
    case .move: L("Movimentação")
    case .trash: L("Lixeira")
    case .delete: L("Exclusão")
    case .directory: L("Criação de pasta")
    }
  }
}

extension FileHistory.Result {
  var title: String {
    switch self {
    case .local: L("Salvo neste Mac")
    case .confirmed: L("Conteúdo verificado no servidor")
    case .acknowledged: L("Aceito pelo servidor")
    case .needsReview: L("Sem confirmação")
    case .cancelled: L("Cancelado")
    }
  }
}

struct FileHistoryView: View {
  let log: FileHistory
  @Environment(\.dismiss) private var dismiss
  @State private var records = [FileHistory.Item]()
  @State private var search = ""
  @State private var action: FileHistory.Action?
  @State private var result: FileHistory.Result?
  @State private var days = 30
  @State private var error: String?
  @State private var refresh = UUID()
  @State private var clearing = false
  @State private var loading = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(L("Atividades por arquivo")).font(.headline)
        Spacer()
        icon("arrow.clockwise", L("Atualizar")) { refresh = UUID() }.disabled(loading)
        Button(L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction)
      }
      Text(
        log.enabled
          ? L("Até 512 registros nos últimos 30 dias. Só neste Mac.")
          : L("Registro desativado. Para ativar, edite os limites da conexão.")
      )
      .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      TextField(L("Buscar caminho ou referência da versão"), text: $search)
        .textFieldStyle(.roundedBorder)
      HStack {
        Picker(L("Operação"), selection: $action) {
          Text(L("Todas as operações")).tag(nil as FileHistory.Action?)
          ForEach(FileHistory.Action.allCases, id: \.self) { item in
            Text(item.title).tag(Optional(item))
          }
        }
        Picker(L("Resultado"), selection: $result) {
          Text(L("Todos os resultados")).tag(nil as FileHistory.Result?)
          ForEach(FileHistory.Result.allCases, id: \.self) { item in
            Text(item.title).tag(Optional(item))
          }
        }
      }.labelsHidden()
      Picker(L("Período"), selection: $days) {
        Text(L("Últimas 24 h")).tag(1)
        Text(L("7 dias")).tag(7)
        Text(L("30 dias")).tag(30)
      }.labelsHidden().pickerStyle(.segmented)
      if let error {
        Text(error).foregroundStyle(.orange)
      } else if log.missedEvents {
        Text(L("Alguns eventos não foram registrados. Confira as pendências.")).foregroundStyle(
          .orange)
      }
      let since = Date().addingTimeInterval(-Double(days) * 86400)
      let visible = records.filter {
        $0.matches(search: search, action: action, result: result, since: since)
      }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 8) {
          if visible.isEmpty && !loading {
            Text(L("Nenhum registro para este filtro.")).foregroundStyle(.secondary)
          }
          ForEach(visible) { item in
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: item.path).lineLimit(2).truncationMode(.middle).help(item.path)
              if let dest = item.destination {
                Text(verbatim: "→ " + dest).lineLimit(2).truncationMode(.middle).help(dest)
              }
              Text(item.action.title + " · " + item.result.title)
                .foregroundStyle(item.result == .needsReview ? Color.orange : Color.secondary)
              HStack {
                Text(item.date.formatted(date: .numeric, time: .standard))
                if let version = item.version {
                  Spacer()
                  Text(verbatim: version).monospaced().textSelection(.enabled)
                }
              }.font(.caption)
            }.textSelection(.enabled)
            Divider()
          }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 4)
      }.frame(height: 252).id(refresh)
      HStack {
        Text(visible.count.formatted() + " / " + records.count.formatted()).monospacedDigit()
        if loading { ProgressView().controlSize(.small) }
        Spacer()
        Button(L("Limpar atividades…")) { clearing = true }.disabled(loading)
      }
    }.padding(18).frame(width: 470)
      .task(id: refresh) {
        loading = true
        defer { loading = false }
        do {
          records = try await log.items()
          error = nil
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
      }
      .confirmationDialog(L("Limpar as atividades desta conexão?"), isPresented: $clearing) {
        Button(L("Limpar atividades"), role: .destructive) {
          Task {
            loading = true
            defer { loading = false }
            do {
              try await Task.detached { [log] in try log.clear() }.value
              records = []
              error = nil
            } catch { self.error = error.localizedDescription }
          }
        }
        Button(L("Cancelar"), role: .cancel) {}
      } message: {
        Text(
          L(
            "Inclui destinos anteriores desta conexão. Os arquivos, as pendências e as versões de recuperação serão mantidos."
          ))
      }
  }
}
