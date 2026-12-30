import MountCore
import SwiftUI

@MainActor
func originalFolderPanel() -> NSSavePanel {
  let panel = NSSavePanel()
  panel.directoryURL = .downloadsDirectory
  panel.nameFieldStringValue = L("Originais no Mac")
  panel.message = L(
    "Escolha um nome novo para a pasta. Para retomar, use o mesmo nome e local. A pasta só aparecerá após a conferência de todos os arquivos."
  )
  return panel
}

struct OfflineOriginalOffer: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  let selection: Set<String>?
  let name: String?
  let plan: EditSession.OfflinePlan
  let dismiss: @MainActor () -> Void

  private func choose() {
    model.saveOfflineOriginals(
      selection, plan: plan, id: id, session: session, panel: originalFolderPanel(),
      started: dismiss)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L("Salvar originais em pasta")).font(.headline)
        Spacer()
        Button(L("Voltar"), action: dismiss).disabled(model.recoveryJobs[id] != nil)
      }
      OfflineDetail(L("Escopo"), selection == nil ? L("Todo o disco") : name ?? L("Seleção"))
      OfflineDetail(L("Arquivos com conteúdo"), plan.storedCount.formatted())
      OfflineDetail(
        L("Tamanho dos originais"),
        ByteCountFormatter.string(fromByteCount: plan.storedBytes, countStyle: .file)
      )
      .help(plan.storedBytes.formatted() + " bytes")
      Text(
        L(
          "A nova pasta mantém a estrutura e o conteúdo da primeira montagem. As edições posteriores ficam de fora."
        ))
      Text(
        L(
          "O Mountly confere os dados no Mac sem consultar o servidor. Para retomar, escolha o mesmo nome e destino."
        )
      )
      .font(.caption).foregroundStyle(.secondary)
      Button(L("Escolher destino…"), action: choose)
        .buttonStyle(.borderedProminent)
        .disabled(!plan.ready || !model.canReviewPending(id))
      CancelRecovery(model: model, id: id)
    }
    .fixedSize(horizontal: false, vertical: true)
  }
}
