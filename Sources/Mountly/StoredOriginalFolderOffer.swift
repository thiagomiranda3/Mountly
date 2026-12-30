import MountCore
import SwiftUI

struct StoredOriginalFolderOffer: View {
  let catalog: StoredOriginals
  let selection: StoredOriginals.Selection
  var skipped: Int? = nil
  let choose: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("Salvar originais em pasta")).font(.headline)
      if let skipped {
        OfflineDetail(L("Escopo"), L("Somente os conferidos"))
        if skipped > 0 { OfflineDetail(L("Sem confirmação"), skipped.formatted()) }
      } else if selection.filter.isEmpty {
        OfflineDetail(L("Escopo"), L("Todos os originais disponíveis"))
      }
      if !selection.filter.isEmpty {
        OfflineDetail(L("Filtro aplicado"), selection.filter).help(selection.filter)
        let outside = catalog.count - selection.count - (skipped ?? 0)
        OfflineDetail(L("Fora do filtro"), outside.formatted())
      }
      OfflineDetail(L("Arquivos em todas as páginas"), selection.count.formatted())
      OfflineDetail(
        L("Tamanho dos originais"),
        StoredOriginals.formattedSize(selection.bytes)
      )
      .help(selection.bytes.formatted() + " bytes")
      if catalog.missing > 0 { OfflineDetail(L("Sem cópia local"), catalog.missing.formatted()) }
      if catalog.incomplete > 0 { OfflineDetail(L("Incompletos"), catalog.incomplete.formatted()) }
      Text(
        L(
          "A nova pasta inclui os arquivos da lista e suas pastas de origem. Pastas vazias e arquivos indisponíveis ou incompletos ficam de fora."
        )
      )
      .font(.callout)
      Text(L("Para retomar, use a mesma lista, o mesmo nome e o mesmo destino."))
        .font(.caption).foregroundStyle(.secondary)
      Button(L("Escolher destino…"), action: choose).buttonStyle(.borderedProminent)
    }
    .fixedSize(horizontal: false, vertical: true)
  }
}
