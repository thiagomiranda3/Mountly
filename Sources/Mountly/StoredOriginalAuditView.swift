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
  let recover: @MainActor (StoredOriginals.Item) -> Void
  let repair: @MainActor (StoredOriginals.Item) -> Void
  let save: @MainActor () -> Void
  @State private var problems: Bool
  @State private var index = 0
  private let limit = 5

  init(
    catalog: StoredOriginals, report: StoredOriginals.Audit,
    recover: @escaping @MainActor (StoredOriginals.Item) -> Void,
    repair: @escaping @MainActor (StoredOriginals.Item) -> Void,
    save: @escaping @MainActor () -> Void
  ) {
    self.catalog = catalog
    self.report = report
    self.recover = recover
    self.repair = repair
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
            if item.canTryWholeFile {
              Button(L("Resgatar…")) { recover(item) }.controlSize(.small)
            }
          }
          if item.canRecreateTable {
            Button(L("Recriar tabela ausente…")) { repair(item) }
              .buttonStyle(.link).font(.caption).accessibilityHint(item.path)
          }
        }
        if shown.count > limit {
          RecoveryPageControls(
            index: index, total: shown.count, limit: limit, count: page.items.count
          ) { index = $0 }
        }
        if page.items.contains(where: \.canTryWholeFile) {
          Text(
            page.items.contains(where: \.canRecreateTable)
              ? L(
                "Resgatar salva uma cópia à parte. Recriar a tabela permite ler o original no disco. Ambas as opções conferem o arquivo inteiro."
              )
              : L(
                "Se apenas a tabela de blocos falhou, tente resgatar o arquivo pela soma do conteúdo inteiro."
              )
          )
          .font(.caption).foregroundStyle(.secondary)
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

struct StoredTableOffer: View {
  let item: StoredOriginals.Item
  let confirm: @MainActor () -> Void
  let cancel: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("Recriar tabela de blocos?")).font(.headline)
      Text(verbatim: item.path).lineLimit(3).truncationMode(.middle).help(item.path)
        .textSelection(.enabled).privacySensitive()
      OfflineDetail(L("Dados a conferir"), StoredOriginals.formattedSize(item.size))
      Text(
        L(
          "O Mountly vai ler o arquivo inteiro e criar a tabela ausente se a soma original conferir. O arquivo, as edições e o servidor permanecerão intactos."
        )
      )
      .font(.callout).foregroundStyle(.secondary)
      HStack {
        Button(L("Cancelar"), action: cancel)
        Spacer()
        Button(L("Recriar tabela"), action: confirm).buttonStyle(.borderedProminent)
      }
    }.fixedSize(horizontal: false, vertical: true)
  }
}

struct StoredFileMeter<Cancel: View>: View {
  let progress: StoredOriginals.FileProgress
  @ViewBuilder let cancel: () -> Cancel

  private var measurement: (String, Double) {
    switch progress {
    case .checkingOriginal(let part): (L("Conferindo o original inteiro…"), part)
    case .copying(let part): (L("Salvando cópia local"), part)
    case .checkingCopy(let part): (L("Conferindo a cópia…"), part)
    }
  }

  var body: some View {
    let (title, value) = measurement
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Text(title)
        Spacer()
        Text(value.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
        cancel()
      }.font(.caption)
      ProgressView(value: value)
    }
  }
}
