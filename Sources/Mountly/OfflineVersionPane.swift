import MountCore
import SwiftUI

/// Created only by an explicit click. Closing the pane cancels the
/// request. Neither a timer nor a network change starts a new one.
struct OfflineVersionPane: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  let selection: Set<String>
  let dismiss: @MainActor () -> Void
  @State private var request: UUID? = UUID()
  @State private var report: OfflineVersionReport?
  @State private var issue: String?
  @State private var scanned = 0
  @State private var confirming = false
  @State private var server: OfflineServerCopy?
  @State private var exporting = false
  @State private var page = 0
  @State private var estimate: Int64?
  @State private var reading: OfflineVersionReport.Reading?

  private func start(bytes: Int64? = nil) {
    confirming = false
    report = nil
    page = 0
    issue = nil
    reading = nil
    scanned = 0
    estimate = bytes
    request = UUID()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(estimate == nil ? L("Versões no servidor") : L("Conteúdo no servidor")).font(.headline)
        Spacer()
        Button(request == nil ? L("Voltar") : L("Cancelar")) {
          if exporting {
            exporting = false
            return
          }
          if server != nil {
            server = nil
            return
          }
          if confirming {
            confirming = false
            return
          }
          request = nil
          dismiss()
        }
      }
      if exporting, let batch = report?.batch {
        OfflineBatchOffer(choice: OfflineBatchChoice(batch)) { choice in
          let panel = NSSavePanel()
          panel.directoryURL = .downloadsDirectory
          panel.nameFieldStringValue = L("Diferenças do servidor")
          panel.message = L("Escolha um nome novo para a pasta que vai receber os arquivos.")
          model.saveOfflineServer(choice, id: id, session: session, panel: panel, started: dismiss)
        }
        .disabled(!model.canReviewPending(id))
        CancelRecovery(model: model, id: id)
      } else if let server {
        OfflineServerOffer(server: server) {
          let panel = NSSavePanel()
          panel.directoryURL = .downloadsDirectory
          panel.nameFieldStringValue =
            L("Servidor") + " - " + (server.path.remoteName ?? L("Arquivo"))
          panel.message = L(
            "Salve uma cópia independente em uma pasta local. Escolha um nome novo.")
          model.saveOfflineServer(server, id: id, session: session, panel: panel, started: dismiss)
        }
        .disabled(!model.canReviewPending(id))
        CancelRecovery(model: model, id: id)
      } else if confirming, let report {
        OfflineContentOffer(report: report) { start(bytes: report.estimatedBytes) }
      } else {
        if let report {
          OfflineVersionResults(report: report, page: $page) { server = $0 }
        } else if let issue {
          Label(L("Conferência incompleta"), systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
          Text(issue).font(.callout).lineLimit(4).help(issue)
        } else if request != nil {
          HStack {
            ProgressView().controlSize(.small)
            if estimate != nil {
              Text(L("Comparando originais…"))
            } else {
              Text(L("Pastas consultadas") + " · " + scanned.formatted()).monospacedDigit()
            }
          }
          if let reading {
            Text(L("Arquivos conferidos") + " · " + reading.completed.formatted())
              .font(.caption).foregroundStyle(.secondary)
            Text(reading.path).lineLimit(1).truncationMode(.middle).help(reading.path)
            HStack {
              Text(L("Leitura") + " \(reading.pass)/\(reading.passes)")
              Spacer()
              Text(
                OfflineContentOffer.format(reading.bytes) + " / "
                  + OfflineContentOffer.format(reading.size))
            }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
          }
        }
        Text(
          estimate == nil
            ? L(
              "Esta consulta compara o registro do Mountly com o servidor. Os originais e as edições ficam intactos."
            )
            : L(
              "A referência é o último envio confirmado ou o original guardado. Os rascunhos ficam de fora."
            )
        )
        .font(.caption).foregroundStyle(.secondary)
        if request == nil {
          if report?.batch != nil {
            Button(L("Salvar diferenças em uma pasta…")) { exporting = true }
          }
          if let report, !report.checksContent, report.comparableFiles > 0 {
            Button(L("Conferir conteúdo…")) { confirming = true }
          }
          Button(estimate == nil ? L("Conferir novamente") : L("Voltar às versões")) { start() }
        }
      }
    }
    .task(id: request) { [request] in
      guard let request else { return }
      do {
        let origin = try MountedOrigin(model, id: id)
        guard origin.bridge?.edits === session else { throw Failure(L("Monte o volume primeiro.")) }
        model.yieldListCheck(id)
        let result: OfflineVersionReport
        if let estimate {
          let updates = LatestUpdate<OfflineVersionReport.Reading>(spacingMS: 180) { update in
            if self.request == request { reading = update }
          }
          defer { updates.finish() }
          result = try await session.checkOfflineContents(
            selection: selection, estimate: estimate, reading: updates.submit)
        } else {
          result = try await session.checkOfflineVersions(selection: selection) { total in
            await MainActor.run {
              if self.request == request { scanned = total }
            }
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

struct OfflineContentOffer: View {
  let report: OfflineVersionReport
  let confirm: () -> Void

  static func format(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("Conferir conteúdo no servidor?")).font(.headline)
      LabeledContent(L("Arquivos de mesmo tamanho"), value: report.comparableFiles.formatted())
      LabeledContent(L("Tráfego estimado"), value: Self.format(report.estimatedBytes))
        .help(report.estimatedBytes.formatted() + " bytes")
      Text(
        L(
          "O Mountly compara os arquivos com o último envio confirmado ou o original guardado. As edições ficam intactas."
        ))
      Text(
        L(
          "Alguns servidores exigem duas leituras. Listagens e novas tentativas podem gerar tráfego adicional e custos."
        )
      )
      .font(.caption).foregroundStyle(.secondary)
      Button(L("Comparar agora"), action: confirm)
    }
  }
}

struct OfflineVersionResults: View {
  let report: OfflineVersionReport
  @Binding var page: Int
  let save: (OfflineServerCopy) -> Void
  private let limit = 5

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(
          (report.checksContent ? L("Conteúdo igual") : L("Mesmo identificador")) + " · "
            + report.matching.formatted())
        Spacer()
        Text(report.completedAt.formatted(date: .abbreviated, time: .shortened))
          .font(.caption).foregroundStyle(.secondary)
      }.monospacedDigit()
      if report.rows.isEmpty {
        if report.checksContent {
          if report.compared > 0 {
            Label(L("Conteúdo conferido"), systemImage: "checkmark.circle").foregroundStyle(.teal)
          } else {
            Text(L("Nenhum conteúdo para comparar.")).foregroundStyle(.secondary)
          }
        } else {
          Label(L("Nenhuma diferença na listagem"), systemImage: "checkmark.circle")
            .foregroundStyle(.teal)
        }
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
            if let file = item.serverCopy {
              Spacer(minLength: 0)
              Button {
                save(file)
              } label: {
                Image(systemName: "square.and.arrow.down").frame(width: 22, height: 22)
              }
              .buttonStyle(.borderless)
              .help(L("Salvar versão do servidor…"))
              .accessibilityLabel(L("Salvar versão do servidor…") + " " + item.path)
            }
          }
        }
        if report.rows.count > limit {
          RecoveryPageControls(
            index: page, total: report.rows.count, limit: limit, count: slice.count
          ) { page = $0 }
        }
      }
      if report.checksContent, report.emptyFiles > 0 {
        Text(L("Vazios na listagem") + " · " + report.emptyFiles.formatted())
          .font(.caption).foregroundStyle(.secondary)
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
    case .differentBytes: (L("Conteúdo diferente"), "exclamationmark.triangle", .orange)
    case .sameBytesNewVersion: (L("Conteúdo igual, metadados diferentes"), "equal.circle", .teal)
    case .unstable: (L("O conteúdo mudou durante a leitura"), "exclamationmark.triangle", .orange)
    case .notPrepared: (L("Original indisponível no Mac"), "arrow.down.circle", .secondary)
    }
  }
}
