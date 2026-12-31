import MountCore
import SwiftUI

/// This view never instantiates UploadReview. The first unacknowledged
/// key is a search hint, not evidence that this Mac owns an upload.
struct BatchPartsSheet: View {
  @ObservedObject var model: Manager
  let storage: Storage
  let record: S3BatchRecord
  let session: Storage.Session
  @Environment(\.dismiss) private var dismiss

  private struct Request: Equatable {
    let id = UUID()
    var attempt: UUID?
  }

  @State private var request = Request()
  @State private var result: S3BatchUploads?
  @State private var selection: S3BatchUploads.Attempt?
  @State private var total: S3BatchUploads.Total?
  @State private var loading = true
  @State private var issue: String?

  var body: some View {
    let action = request
    BatchPartLayout(profile: storage.profile, key: record.multipartCandidate) {
      if loading {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
      } else if let issue {
        Text(issue).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
      } else if let selection, let total {
        BatchPartTotal(
          started: selection.started, suffix: selection.suffix,
          count: total.count, bytes: total.bytes)
      } else if let result {
        if result.attempts.isEmpty {
          Text(
            L(
              "O servidor não listou envios pendentes para esta chave. Para conferir o arquivo publicado, volte ao lote e consulte o S3."
            )
          )
          .font(.callout)
        } else {
          choices(result)
        }
      }
    } controls: {
      HStack {
        if !loading {
          Button(L("Atualizar")) { request = Request() }
          if let result, result.attempts.count > 1, selection != nil {
            Button(L("Ver todos")) {
              selection = nil
              total = nil
              issue = nil
            }
          }
        }
        Spacer()
        Button(loading ? L("Cancelar") : L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }
    .task(id: action) { await fetch(action) }
  }

  private func choices(_ result: S3BatchUploads) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(L("Escolha um envio para consultar as partes.")).font(.callout)
      ScrollView {
        LazyVStack(spacing: 6) {
          ForEach(result.attempts) { attempt in
            Button {
              request = Request(attempt: attempt.id)
            } label: {
              HStack {
                Text(attempt.started.formatted(date: .abbreviated, time: .standard))
                Spacer()
                Text(verbatim: "…" + attempt.suffix).font(.callout.monospaced())
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
              }
              .padding(8).background(
                .quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
            }.buttonStyle(.plain)
          }
        }
      }.frame(height: 140)
    }
  }

  private func fetch(_ action: Request) async {
    guard request == action else { return }
    loading = true
    issue = nil
    total = nil
    selection = nil
    if action.attempt == nil { result = nil }
    defer { if request == action { loading = false } }
    do {
      let origin = try CopyOrigin(model, id: storage.profile.id)
      func requireCurrent() throws {
        try Task.checkCancellation()
        guard request == action else { throw CancellationError() }
        guard origin.bridge.storage === storage else {
          throw Failure(L("A sessão mudou. Reinicie a leitura para conferir a versão do arquivo."))
        }
        try origin.requireAvailable(model)
        try storage.checkSession(session)
      }
      try requireCurrent()
      let list: S3BatchUploads
      if let result, action.attempt != nil {
        list = result
      } else {
        list = try await record.pendingUploads(on: storage, session: session)
        try requireCurrent()
        result = list
      }
      guard let id = action.attempt ?? (list.attempts.count == 1 ? list.attempts.first?.id : nil),
        let attempt = list.attempts.first(where: { $0.id == id })
      else { return }
      selection = attempt
      let measured = try await list.parts(of: id, on: storage)
      try requireCurrent()
      total = measured
    } catch {
      if request == action && !Task.isCancelled { issue = error.localizedDescription }
    }
  }
}

struct BatchPartPath: View {
  let bucket: String
  let root: String
  let key: String

  var body: some View {
    let address = (["s3:", "", bucket] + root.remoteParts + [key]).joined(separator: "/")
    ViewThatFits(in: .vertical) {
      ExactPathLabel(value: address).fixedSize(horizontal: false, vertical: true)
      ScrollView { ExactPathLabel(value: address) }
    }.frame(maxWidth: .infinity, maxHeight: 112, alignment: .leading)
      .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
      .textSelection(.enabled).privacySensitive()
  }
}

struct BatchPartTotal: View {
  let started: Date
  let suffix: String
  let count: Int
  let bytes: Int64

  var body: some View {
    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
      GridRow {
        Text(L("Início")).foregroundStyle(.secondary)
        Text(started.formatted(date: .abbreviated, time: .standard))
      }
      GridRow {
        Text(L("Fim do identificador")).foregroundStyle(.secondary)
        Text(verbatim: "…" + suffix).font(.callout.monospaced())
      }
      GridRow {
        Text(L("Partes")).foregroundStyle(.secondary)
        Text(
          count.formatted() + " · "
            + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        )
        .fontWeight(.medium)
      }
    }.font(.callout.monospacedDigit())
  }
}

struct BatchPartLayout<Status: View, Controls: View>: View {
  let profile: Profile
  let key: String?
  @ViewBuilder let status: Status
  @ViewBuilder let controls: Controls

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(L("Partes pendentes no S3"), systemImage: "tray.full")
        .font(.title3.bold())
      Text(L("Primeiro item sem recibo neste lote")).font(.callout).foregroundStyle(.secondary)
      if let key {
        BatchPartPath(bucket: profile.bucket, root: profile.root, key: key)
      }
      status
      Text(
        L(
          "Partes soltas não confirmam a publicação do arquivo. Podem pertencer a outro cliente. Esta consulta é somente leitura."
        )
      )
      .font(.callout).foregroundStyle(.secondary)
      controls
    }
    .padding(20).frame(width: 500).fixedSize(horizontal: false, vertical: true)
  }
}
