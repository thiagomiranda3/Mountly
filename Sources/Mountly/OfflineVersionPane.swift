import MountCore
import SwiftUI

/// Created only by an explicit click. Closing the pane cancels the
/// request. Neither a timer nor a network change starts a new one.
struct OfflineVersionPane: View {
  let model: Manager
  let id: UUID
  let session: EditSession
  let selection: Set<String>
  let dismiss: () -> Void
  @State private var request: UUID? = UUID()
  @State private var report: OfflineVersionReport?
  @State private var issue: String?
  @State private var scanned = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L("Versões no servidor")).font(.headline)
        Spacer()
        Button(request == nil ? L("Voltar") : L("Cancelar")) {
          request = nil
          dismiss()
        }
      }
      if let report {
        OfflineVersionResults(report: report)
      } else if let issue {
        Label(L("Conferência incompleta"), systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange)
        Text(issue).font(.callout).lineLimit(4).help(issue)
      } else if request != nil {
        HStack {
          ProgressView().controlSize(.small)
          Text(L("Pastas consultadas") + " · " + scanned.formatted()).monospacedDigit()
        }
      }
      Text(
        L(
          "Esta consulta compara o registro do Mountly com o servidor. Os originais e as edições ficam intactos."
        )
      )
      .font(.caption).foregroundStyle(.secondary)
      if request == nil {
        Button(L("Conferir novamente")) {
          report = nil
          issue = nil
          scanned = 0
          request = UUID()
        }
      }
    }
    .task(id: request) { [request] in
      guard let request else { return }
      do {
        let origin = try MountedOrigin(model, id: id)
        guard origin.bridge?.edits === session else { throw Failure(L("Monte o volume primeiro.")) }
        let result = try await session.checkOfflineVersions(selection: selection) { total in
          await MainActor.run {
            if self.request == request { scanned = total }
          }
        }
        try origin.requireMounted(model)
        if self.request == request { report = result }
      } catch {
        if !Task.isCancelled && self.request == request { issue = error.localizedDescription }
      }
      if self.request == request { self.request = nil }
    }
    .onDisappear { request = nil }
  }
}

struct OfflineVersionResults: View {
  let report: OfflineVersionReport
  @State private var page = 0
  private let limit = 5

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L("Mesma versão") + " · " + report.matching.formatted())
        Spacer()
        Text(report.completedAt.formatted(date: .abbreviated, time: .shortened))
          .font(.caption).foregroundStyle(.secondary)
      }.monospacedDigit()
      if report.rows.isEmpty {
        Label(L("Nenhuma diferença na listagem"), systemImage: "checkmark.circle").foregroundStyle(
          .teal)
      } else {
        let first = page * limit
        let slice = report.rows.dropFirst(first).prefix(limit)
        ForEach(slice) { item in
          let style = appearance(item.finding)
          HStack(spacing: 9) {
            Image(systemName: style.symbol).frame(width: 18).foregroundStyle(style.color)
            VStack(alignment: .leading, spacing: 2) {
              Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path).textSelection(
                .enabled)
              let note = style.label + (item.otherName.map { " · " + $0 } ?? "")
              Text(note).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(note)
            }
          }
        }
        if report.rows.count > limit {
          RecoveryPageControls(
            index: page, total: report.rows.count, limit: limit, count: slice.count
          ) { page = $0 }
        }
      }
      if let unknown = report.counts[.uncertain] {
        Text(
          L("Sem versão confiável") + " · " + unknown.formatted() + ". "
            + L("Data e tamanho iguais não comprovam o conteúdo.")
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private func appearance(_ finding: OfflineVersionReport.Finding) -> (
    label: String, symbol: String, color: Color
  ) {
    switch finding {
    case .added: (L("Novo na listagem"), "plus.circle", .blue)
    case .changed: (L("Metadados ou versão diferentes"), "arrow.triangle.2.circlepath", .orange)
    case .unlisted: (L("Não listado pelo servidor"), "questionmark.folder", .orange)
    case .spelling: (L("Nome diferente"), "textformat", .orange)
    case .uncertain: (L("Sem versão confiável"), "questionmark.circle", .secondary)
    }
  }
}
