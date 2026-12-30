import MountCore
import SwiftUI

protocol OfflineServerExport: Sendable {
  var displayName: String { get }
  func validate(_ storage: Storage) throws
  @concurrent func save(
    from storage: Storage, to destination: URL, approval: CopyApproval, control: DownloadControl,
    progress: @escaping @Sendable (Int64, Int64) async -> Void
  ) async throws
}

extension OfflineServerCopy: OfflineServerExport {
  var displayName: String { path }
}

extension OfflineBatchChoice: OfflineServerExport {
  var displayName: String { L("Diferenças") + " · " + count.formatted() }
  func validate(_ storage: Storage) throws {
    guard count > 0 else { throw Failure(L("Selecione ao menos um arquivo.")) }
    try batch.validate(storage)
  }
}

extension Manager {
  /// The menu can close as soon as the system panel takes focus. The
  /// connection owns the chooser until a copy gets its own control.
  @discardableResult
  func saveOfflineServer(
    _ server: any OfflineServerExport, id: UUID, session: EditSession, panel: any MountFilePanel,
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
      let display = L("Servidor") + " · " + server.displayName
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

struct OfflineBatchOffer: View {
  @State var choice: OfflineBatchChoice
  let choose: (OfflineBatchChoice) -> Void
  @State private var page = 0
  private let limit = 4

  var body: some View {
    let files = choice.batch.files
    let start = page * limit
    let end = min(files.count, start + limit)
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L("Novos ou alterados")).font(.headline)
        Spacer()
        Button(L("Todos")) { choice.selectAll(true) }.disabled(choice.count == files.count)
        Button(L("Limpar")) { choice.selectAll(false) }.disabled(choice.count == 0)
      }
      if choice.batch.omitted > 0 {
        Text(
          L("Outros itens do relatório fora desta lista") + " · " + choice.batch.omitted.formatted()
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      ForEach(start..<end, id: \.self) { index in
        let file = files[index]
        HStack {
          Toggle(
            isOn: Binding(
              get: { choice.includes(index) }, set: { choice.set(index, enabled: $0) }
            )
          ) {
            Text(verbatim: file.path).lineLimit(2).truncationMode(.middle)
          }
          .toggleStyle(.checkbox).help(file.path)
          Spacer(minLength: 4)
          Text(OfflineContentOffer.format(file.size)).font(.caption)
            .foregroundStyle(.secondary).fixedSize().help(file.size.formatted() + " bytes")
        }
      }
      if files.count > limit {
        RecoveryPageControls(index: page, total: files.count, limit: limit, count: end - start) {
          page = $0
        }
      }
      Divider()
      LabeledContent(L("Arquivos para salvar"), value: choice.count.formatted())
      LabeledContent(L("Tamanho"), value: OfflineContentOffer.format(choice.size))
        .help(choice.size.formatted() + " bytes")
      LabeledContent(
        L("Tráfego estimado"), value: OfflineContentOffer.format(choice.estimatedBytes)
      )
      .help(choice.estimatedBytes.formatted() + " bytes")
      Text(
        L(
          "Os caminhos serão mantidos dentro de uma pasta nova. Os rascunhos e o servidor ficam intactos."
        )
      )
      .font(.callout)
      Text(
        L(
          "Um arquivo sem comparação de conteúdo exige duas leituras. Retomar pode gerar tráfego extra."
        )
      )
      .font(.caption).foregroundStyle(.secondary)
      Button(L("Escolher destino…")) { choose(choice) }.disabled(choice.count == 0)
    }
    .monospacedDigit()
  }
}
