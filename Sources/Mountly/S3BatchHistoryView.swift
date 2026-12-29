import MountCore
import SwiftUI

struct S3BatchHistoryView: View {
  let model: Manager
  let storage: Storage
  @Environment(\.dismiss) private var dismiss
  @State var records: [S3BatchRecord.Summary]?
  @State private var selected: S3BatchRecord.Summary?
  @State private var generation = 0
  @State private var failure: String?

  private func reload() {
    selected = nil
    records = nil
    failure = nil
    generation &+= 1
  }

  var body: some View {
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
          if let records {
            if records.isEmpty {
              ContentUnavailableView(
                L("Nenhum lote para revisar."), systemImage: "checkmark.circle")
            } else {
              list(records)
            }
          } else if let failure {
            Text(failure).foregroundStyle(.orange).textSelection(.enabled)
          } else {
            ProgressView().controlSize(.small)
          }
        }.frame(maxWidth: .infinity, minHeight: 215, maxHeight: 215)
        HStack {
          Spacer()
          Button(L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
      }
    }
    .padding(20)
    .frame(width: 580)
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: generation) {
      guard records == nil else { return }
      do {
        let all = try await S3BatchRecord.list(storage.profile.id)
        try Task.checkCancellation()
        records = all
      } catch {
        if !Task.isCancelled { failure = error.localizedDescription }
      }
    }
  }

  private func list(_ batches: [S3BatchRecord.Summary]) -> some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 9) {
        ForEach(batches) { row in
          HStack {
            Text(
              row.date == .distantPast
                ? L("Sem data") : row.date.formatted(date: .abbreviated, time: .standard)
            )
            .monospacedDigit()
            Text(String(row.id.lastPathComponent.prefix(8))).font(.caption.monospaced())
              .foregroundStyle(.secondary)
            Spacer()
            Button(L("Revisar")) { selected = row }
          }
          Divider()
        }
      }.padding(12)
    }.background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
  }
}
