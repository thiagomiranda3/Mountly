import MountCore
import SwiftUI

extension Manager {
  /// The menu can close as soon as the system panel takes focus. The
  /// connection owns the chooser until a copy gets its own control.
  @discardableResult
  func saveOfflineServer(
    _ server: OfflineServerCopy, id: UUID, session: EditSession, panel: any MountFilePanel,
    started: @escaping @MainActor () -> Void = {}
  ) -> Task<Void, Never>? {
    runRecovery(id) { [self] in
      let origin = try CopyOrigin(self, id: id)
      let storage = origin.bridge.storage
      @MainActor func validate() throws {
        try origin.requireAvailable(self)
        guard origin.bridge.edits === session else { throw Failure(L("Monte o volume primeiro.")) }
        try server.validate(storage)
      }
      try validate()
      guard let destination = try await chooseURL(panel, on: origin.mount) else { return }
      let approval = try await origin.approve(self, file: destination, freeName: true)
      try validate()
      let display = L("Servidor") + " · " + server.path
      runCopy(storage, dest: destination, display: display, indicators: []) {
        [self] control, report in
        try origin.requireAvailable(self, control: control)
        try await server.save(
          from: storage, to: destination, approval: approval, control: control, progress: report)
      }
      started()
    }
  }
}

struct OfflineServerOffer: View {
  let server: OfflineServerCopy
  let choose: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("Salvar versão do servidor")).font(.headline)
      Text(verbatim: server.path).lineLimit(2).truncationMode(.middle).help(server.path)
      LabeledContent(L("Tamanho"), value: OfflineContentOffer.format(server.size))
        .help(server.size.formatted() + " bytes")
      LabeledContent(
        L("Tráfego estimado"), value: OfflineContentOffer.format(server.estimatedBytes)
      )
      .help(server.estimatedBytes.formatted() + " bytes")
      if server.size > 0 {
        Text(
          server.compared
            ? L("O Mountly só salva a cópia se o conteúdo for o mesmo que você comparou.")
            : L(
              "O Mountly lê o arquivo duas vezes e só salva a cópia se as duas leituras coincidirem."
            ))
      }
      Text(
        L(
          "Escolha um nome novo. O rascunho e o servidor ficam intactos. Novas tentativas podem gerar tráfego adicional."
        )
      )
      .font(.caption).foregroundStyle(.secondary)
      Button(L("Escolher destino…"), action: choose)
    }
  }
}
