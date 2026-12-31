import MountCore
import SwiftUI

struct S3BatchDetails: View {
  let model: Manager
  let storage: Storage
  let summary: S3BatchRecord.Summary
  let back: () -> Void
  let reloaded: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State var record: S3BatchRecord?
  @State var report: S3BatchReport?
  @State var outcome = S3BatchReport.Outcome.unconfirmed
  @State private var withReceipt = false
  @State private var sample: ContentBatch.Progress?
  @State private var issue: String?
  @State private var moving = false
  @State private var confirmMove = false
  @State private var checkParts: PendingSession?
  private struct PendingSession: Identifiable {
    let id = UUID()
    let session: Storage.Session
  }
  @State private var request: Request?
  private struct Request: Equatable {
    let id = UUID()
    let session: UInt64
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let record {
        let root = storage.profile.bucket.appendingRemote(
          storage.profile.root.remoteParts.joined(separator: "/"))
        AdditionLocations(source: record.source, destination: root)
        HStack {
          Text(record.started.formatted(date: .abbreviated, time: .standard))
            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
          Spacer()
          if request == nil {
            if record.multipartCandidate != nil {
              Button(L("Consultar partes…")) {
                checkParts = PendingSession(session: storage.currentSession)
              }.controlSize(.small).help(L("Consultar partes do primeiro item sem recibo."))
            }
            Menu(L("Registro local")) {
              Button(L("Mostrar registro no Finder"), action: reveal)
              Button(L("Mover para o Lixo…")) { confirmMove = true }
            }.fixedSize().controlSize(.small)
          }
        }
        if let sample {
          ReviewReadProgress(sample: sample, count: record.count, total: nil)
        } else if let report {
          results(report)
        } else {
          approval(record)
        }
      } else if issue == nil {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
      }
      if let issue {
        Text(issue).font(.callout).foregroundStyle(.orange).lineLimit(4).textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
      buttons
    }.disabled(moving)
      .task {
        guard record == nil else { return }
        do {
          let value = try await S3BatchRecord.load(summary, profile: storage.profile)
          try Task.checkCancellation()
          withReceipt = value.confirmed == value.count
          record = value
        } catch {
          if !Task.isCancelled { issue = error.localizedDescription }
        }
      }
      .task(id: request) {
        guard let request, let record else { return }
        await inspect(request, record)
      }
      .sheet(item: $checkParts) { job in
        if let record {
          BatchPartsSheet(model: model, storage: storage, record: record, session: job.session)
        }
      }
      .confirmationDialog(
        L("Mover o registro local para o Lixo?"), isPresented: $confirmMove,
        titleVisibility: .visible
      ) {
        Button(L("Mover para o Lixo"), role: .destructive) { moving = true }
        Button(L("Cancelar"), role: .cancel) {}
      } message: {
        Text(L("Os arquivos de origem e os objetos no S3 permanecerão intactos."))
      }
      .task(id: moving) {
        guard moving, let record else { return }
        do {
          try await record.trash()
          reloaded()
        } catch {
          if !Task.isCancelled {
            moving = false
            issue = error.localizedDescription
          }
        }
      }
  }

  private var buttons: some View {
    HStack {
      if request == nil {
        Button(L("Voltar"), action: back)
        if record == nil, issue != nil { Button(L("Mostrar no Finder"), action: reveal) }
      }
      Spacer()
      Button(request == nil ? L("Fechar") : L("Cancelar")) { dismiss() }
        .keyboardShortcut(.cancelAction)
      if record != nil, request == nil {
        Button(report == nil ? L("Consultar o S3") : L("Conferir novamente")) {
          report = nil
          issue = nil
          sample = .starting
          request = Request(session: storage.sessionGeneration)
        }.buttonStyle(.borderedProminent)
      }
    }
  }

  private func reveal() {
    NSWorkspace.shared.activateFileViewerSelecting([summary.id])
  }

  private func inspect(_ job: Request, _ record: S3BatchRecord) async {
    let id = storage.profile.id
    let updates = LatestUpdate<ContentBatch.Progress>(spacingMS: 160) { value in
      if request == job { sample = value }
    }
    defer {
      updates.finish()
      if request == job {
        sample = nil
        request = nil
      }
    }
    do {
      guard model.bridges[id]?.storage === storage, model.mounts[id] != nil,
        model.working[id] == nil, model.copies[id] == nil, model.transfers[id] == nil
      else { throw Failure(L("Volume ocupado.")) }
      let result = try await record.check(
        using: storage, session: job.session, progress: updates.submit)
      try Task.checkCancellation()
      guard model.bridges[id]?.storage === storage, job.session == storage.sessionGeneration else {
        throw Failure(L("A sessão mudou. Reinicie a leitura para conferir a versão do arquivo."))
      }
      outcome = result.firstOutcome
      report = result
    } catch {
      if !Task.isCancelled { issue = error.localizedDescription }
    }
  }

  @ViewBuilder private func approval(_ record: S3BatchRecord) -> some View {
    let pending = record.count - record.confirmed
    Picker(L("Registro local"), selection: $withReceipt) {
      Text(L("Sem recibo") + " · " + pending.formatted()).tag(false)
      Text(L("Com recibo") + " · " + record.confirmed.formatted()).tag(true)
    }.pickerStyle(.segmented).labelsHidden()
    let offset = withReceipt ? 0 : record.confirmed
    ReviewPathPage(count: withReceipt ? record.confirmed : pending) { range in
      record.paths((offset + range.lowerBound)..<(offset + range.upperBound))
    }.id(withReceipt)
    Text(
      String(
        format: L(
          "A leitura estimada no S3 é de %@. Consultas e tráfego podem gerar custos."
        ), readSize(record.bytes))
    )
    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    Text(L("Nenhuma gravação será repetida. Para enviar itens ausentes, faça outra simulação."))
      .font(.callout).fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private func results(_ report: S3BatchReport) -> some View {
    Picker(L("Resultado"), selection: $outcome) {
      ForEach(S3BatchReport.Outcome.allCases, id: \.self) { key in
        Text(key.label + " · " + report.count(key).formatted()).tag(key)
      }
    }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
    ReviewPathPage(count: report.count(outcome)) { report.paths(outcome, $0) }.id(outcome)
    Text(report.count(outcome) > 0 ? outcome.explanation : "")
      .font(.callout).fixedSize(horizontal: false, vertical: true)
      .frame(minHeight: 35, alignment: .topLeading)
    HStack {
      Text(report.finished.formatted(date: .abbreviated, time: .standard))
      Spacer()
      Text(String(format: L("%@ lidos"), readSize(report.received)))
    }.font(.callout.monospacedDigit()).foregroundStyle(.secondary)
  }
}

extension S3BatchReport.Outcome {
  fileprivate var label: String {
    switch self {
    case .confirmed: L("Confirmados")
    case .unconfirmed: L("Sem recibo")
    case .missing: L("Ausentes")
    case .different: L("Diferentes")
    }
  }

  fileprivate var explanation: String {
    switch self {
    case .confirmed: L("Este Mac recebeu a confirmação e o conteúdo ainda confere.")
    case .unconfirmed:
      L(
        "O conteúdo confere. O registro não tem recibo para estes itens e outro cliente pode tê-los criado."
      )
    case .missing:
      L(
        "Esses caminhos não apareceram nas duas listagens. Simule uma nova transferência antes de enviar."
      )
    case .different:
      L("O conteúdo ou tipo no S3 difere do que foi aprovado. Os itens foram preservados.")
    }
  }
}
