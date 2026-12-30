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

private enum OfflineExport: Sendable {
  case server(any OfflineServerExport)
  case originals(Set<String>?, EditSession.OfflinePlan)
}

extension Manager {
  /// The menu can close as soon as the system panel takes focus. The
  /// connection owns the chooser until a copy gets its own control.
  @discardableResult
  func saveOfflineServer(
    _ server: any OfflineServerExport, id: UUID, session: EditSession, panel: any MountFilePanel,
    started: @escaping @MainActor () -> Void = {}
  ) -> Task<Void, Never>? {
    saveOffline(.server(server), id: id, session: session, panel: panel, started: started)
  }

  @discardableResult
  func saveOfflineOriginals(
    _ paths: Set<String>?, plan: EditSession.OfflinePlan, id: UUID, session: EditSession,
    panel: any MountFilePanel, started: @escaping @MainActor () -> Void = {}
  ) -> Task<Void, Never>? {
    saveOffline(.originals(paths, plan), id: id, session: session, panel: panel, started: started)
  }

  private func saveOffline(
    _ choice: OfflineExport, id: UUID, session: EditSession, panel: any MountFilePanel,
    started: @escaping @MainActor () -> Void
  ) -> Task<Void, Never>? {
    runRecovery(id) { [self] in
      let origin = try CopyOrigin(self, id: id)
      let storage = origin.bridge.storage
      @MainActor func validate() throws {
        try origin.requireAvailable(self)
        guard origin.bridge.edits === session else { throw Failure(L("Monte o volume primeiro.")) }
        switch choice {
        case .server(let server):
          try server.validate(storage)
        case .originals(_, let plan):
          guard plan.ready else { throw Failure(L("Prepare o disco para uso offline primeiro.")) }
        }
      }
      try validate()
      guard let destination = try await chooseURL(panel, on: origin.mount) else { return }
      let approval = try await origin.approve(self, file: destination, freeName: true)
      try validate()
      let display: String
      switch choice {
      case .server(let server): display = L("Servidor") + " · " + server.displayName
      case .originals: display = L("Originais no Mac")
      }
      runCopy(storage, dest: destination, display: display, indicators: []) {
        [self] control, report in
        try origin.requireAvailable(self, control: control)
        switch choice {
        case .server(let server):
          try await server.save(
            from: storage, to: destination, approval: approval, control: control, progress: report)
        case .originals(let paths, let plan):
          try await session.saveOfflineOriginals(
            selection: paths, plan: plan, to: destination, approval: approval, control: control,
            progress: report)
        }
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
