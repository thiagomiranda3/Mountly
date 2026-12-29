import MountCore
import SwiftUI

struct S3BatchHistoryView: View {
  let model: Manager
  let storage: Storage
  @Environment(\.dismiss) private var dismiss
  @State var page: S3BatchRecord.HistoryPage?
  @State private var selected: S3BatchRecord.Summary?
  @State private var generation = 0
  @State private var index = 0
  @State private var failure: String?

  private func request(_ target: Int) {
    selected = nil
    page = nil
    index = target
    failure = nil
    generation &+= 1
  }

  private func reload() { request(page?.index ?? index) }

  var body: some View {
    let revision = generation
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Label(L("Lotes do S3"), systemImage: "list.bullet.rectangle")
          .font(.title3.bold())
        Spacer()
        Text(storage.profile.name).foregroundStyle(.secondary).lineLimit(1)
        if selected == nil {
          icon("arrow.clockwise", L("Atualizar"), reload)
        }
      }
      if let selected {
        S3BatchDetails(
          model: model, storage: storage, summary: selected,
          back: { self.selected = nil }, reloaded: reload
        ).id(selected.id)
      } else {
        Text(
          L(
            "O registro mostra as confirmações recebidas por este Mac. Selecione um lote para conferir o estado atual no S3."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        Group {
          if let page {
            if page.total == 0 {
              ContentUnavailableView(
                L("Nenhum lote para revisar."), systemImage: "checkmark.circle")
            } else {
              list(page.records)
            }
          } else if let failure {
            Text(failure).foregroundStyle(.orange).textSelection(.enabled)
          } else {
            ProgressView().controlSize(.small)
          }
        }.frame(maxWidth: .infinity, minHeight: 215, maxHeight: 215)
        HStack(spacing: 16) {
          if let page, page.total > S3BatchRecord.HistoryPage.limit {
            RecoveryPageControls(
              index: page.index, total: page.total, limit: S3BatchRecord.HistoryPage.limit,
              count: page.records.count, select: request)
          } else {
            Spacer()
          }
          Button(L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
      }
    }
    .padding(20)
    .frame(width: 580)
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: revision) {
      guard page == nil else { return }
      do {
        let next = try await S3BatchRecord.history(storage.profile.id, index: index)
        try Task.checkCancellation()
        if revision == generation { page = next }
      } catch {
        if !Task.isCancelled, revision == generation { failure = error.localizedDescription }
      }
    }
  }

  private func list(_ batches: [S3BatchRecord.Summary]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(batches) { row in
        HStack {
          Text(
            row.date == .distantPast
              ? L("Sem data") : row.date.formatted(date: .abbreviated, time: .standard)
          ).monospacedDigit()
          Text(String(row.id.lastPathComponent.prefix(8))).font(.caption.monospaced())
            .lineLimit(1).foregroundStyle(.secondary).help(row.id.lastPathComponent)
          Spacer()
          if row.recognized {
            Button(L("Revisar")) { selected = row }
          } else {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
              .help(L("Registro incompleto.")).accessibilityLabel(L("Registro incompleto."))
            Button(L("Mostrar no Finder")) {
              NSWorkspace.shared.activateFileViewerSelecting([row.id])
            }
          }
        }
        if row.id != batches.last?.id { Divider() }
      }
      Spacer(minLength: 0)
    }
    .padding(12)
    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
  }
}
