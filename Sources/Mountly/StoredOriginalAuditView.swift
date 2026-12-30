import MountCore
import SwiftUI

struct StoredOriginalAuditProgress: View {
  let selection: StoredOriginals.Selection
  let sample: EditSession.OfflineAudit?
  let cancel: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(L("Conferindo os blocos…")).font(.headline)
      ProgressView(value: Double(sample?.files ?? 0), total: Double(max(1, selection.count)))
      OfflineDetail(
        L("Arquivos analisados"),
        (sample?.files ?? 0).formatted() + " / " + selection.count.formatted())
      OfflineDetail(
        L("Dados lidos"),
        StoredOriginals.formattedSize(sample?.bytes ?? 0))
      Button(L("Cancelar"), action: cancel)
    }
  }
}

struct StoredOriginalAuditView: View {
  let catalog: StoredOriginals
  let report: StoredOriginals.Audit
  let save: @MainActor () -> Void
  @State private var problems: Bool
  @State private var index = 0
  private let limit = 5

  init(
    catalog: StoredOriginals, report: StoredOriginals.Audit, save: @escaping @MainActor () -> Void
  ) {
    self.catalog = catalog
    self.report = report
    self.save = save
    _problems = State(initialValue: report.unconfirmed.count > 0)
  }

  private func count(_ label: String, _ items: StoredOriginals.Selection) -> String {
    label + " · " + items.count.formatted()
  }

  var body: some View {
    let ok = report.verified
    let failed = report.unconfirmed
    let shown = problems ? failed : ok
    VStack(alignment: .leading, spacing: 10) {
      if !ok.filter.isEmpty { OfflineDetail(L("Filtro aplicado"), ok.filter).help(ok.filter) }
      if failed.count > 0 && ok.count > 0 {
        Picker(
          L("Arquivos"),
          selection: Binding(
            get: { problems },
            set: {
              index = 0
              problems = $0
            }
          )
        ) {
          Text(count(L("Sem confirmação"), failed)).tag(true)
          Text(count(L("Conferidos"), ok)).tag(false)
        }.pickerStyle(.segmented).labelsHidden()
      } else if failed.count > 0 {
        Label(count(L("Sem confirmação"), failed), systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange)
      } else {
        Label(count(L("Conferidos"), ok), systemImage: "checkmark.circle.fill")
          .foregroundStyle(.teal)
      }
      if let page = try? catalog.page(of: shown, offset: index * limit, limit: limit) {
        ForEach(page.items) { item in
          HStack {
            Text(verbatim: item.path).lineLimit(1).truncationMode(.middle)
              .help(item.path).textSelection(.enabled)
            Spacer(minLength: 6)
            Text(StoredOriginals.formattedSize(item.size))
              .font(.caption).foregroundStyle(.secondary).monospacedDigit()
          }
        }
        if shown.count > limit {
          RecoveryPageControls(
            index: index, total: shown.count, limit: limit, count: page.items.count
          ) { index = $0 }
        }
        if ok.count == 0 {
          Text(
            L("Não foi possível confirmar nenhum arquivo desta lista. Preserve a pasta do disco.")
          )
          .foregroundStyle(.orange)
        } else {
          Text(
            failed.count > 0
              ? L(
                "Os arquivos sem confirmação ficam de fora. Os demais serão conferidos novamente durante a cópia."
              )
              : L("Os arquivos serão conferidos novamente durante a cópia.")
          )
          .font(.callout).foregroundStyle(.secondary)
          Button(count(L("Salvar conferidos em pasta…"), ok), action: save)
            .buttonStyle(.borderedProminent)
        }
      } else {
        Text(L("O disco de edição não está disponível.")).foregroundStyle(.orange)
      }
    }.fixedSize(horizontal: false, vertical: true)
  }
}
