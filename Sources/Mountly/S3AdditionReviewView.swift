import MountCore
import SwiftUI

struct S3AdditionReviewView: View {
  let model: Manager
  let plan: TransferPreview
  let matching: [Int]?
  @Environment(\.dismiss) private var dismiss
  @State var selection: S3AdditionSelection?
  @State var review: ReviewedS3Additions?
  @State private var includeHidden = false
  @State private var checking = false
  @State private var starting: Task<Void, Never>?
  @State var meter: S3ReviewMeter?
  @State private var issue: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(L("Enviar itens novos ao S3"), systemImage: "arrow.up.doc")
        .font(.title3.bold())
      if let selection {
        let profile = selection.storage.profile
        AdditionLocations(
          source: selection.local.path, destination: profile.name + " · s3://" + profile.bucket)
        AdditionSummary(
          files: selection.files, folders: selection.folders, bytes: selection.bytes,
          paths: selection.paths
        ).id(includeHidden)
        if selection.dotFiles > 0 {
          Toggle(
            isOn: Binding(
              get: { includeHidden },
              set: { next in
                self.selection = nil
                review = nil
                meter = nil
                issue = nil
                checking = false
                includeHidden = next
              })
          ) {
            Text(L("Incluir nomes iniciados por ponto") + " · " + selection.dotFiles.formatted())
          }.disabled(checking && review == nil)
        }
        if !selection.items.isEmpty {
          VStack(alignment: .leading, spacing: 6) {
            if selection.markers > 0 {
              Text(L("Pastas vazias no S3") + " · " + selection.markers.formatted())
            }
            Text(
              L(
                "Só o conteúdo dos arquivos será enviado. Os itens existentes serão preservados. A conferência relê os dados no S3 e pode gerar custos."
              ))
            Text(
              L(
                "Pausar ou cancelar aguarda o item em curso. Se o lote parar, consulte Recuperação → Lotes do S3."
              )
            )
          }
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
          Text(L("Nenhum item novo selecionado.")).font(.callout).foregroundStyle(.secondary)
        }
      }
      if let meter, issue == nil, review == nil {
        S3ReviewDetails(meter: meter, preparing: true)
      }
      if let issue {
        Text(issue).foregroundStyle(.orange).lineLimit(5).textSelection(.enabled)
      }
      HStack {
        Button(L("Cancelar")) {
          starting?.cancel(); dismiss()
        }.keyboardShortcut(.cancelAction)
        Spacer()
        if issue == nil {
          if starting != nil {
            ProgressView().controlSize(.small)
          } else if let review {
            Button(L("Enviar novos")) {
              guard starting == nil else { return }
              let preview = model.transferPreview
              starting = Task {
                defer { starting = nil }
                do {
                  try await model.startS3Additions(review)
                  dismiss()
                  if model.transferPreview === preview { preview?.window.close() }
                } catch {
                  if !Task.isCancelled { issue = error.localizedDescription }
                }
              }
            }.buttonStyle(.borderedProminent)
          } else if checking || selection == nil || meter != nil {
            if meter == nil {
              ProgressView().controlSize(.small)
              Text(L("Conferindo…")).font(.callout).foregroundStyle(.secondary)
            }
          } else if selection?.items.isEmpty == false {
            Button(L("Conferir arquivos")) { checking = true }
              .help(L("Confere os arquivos locais sem enviar dados."))
          }
        }
      }
    }
    .padding(20)
    .frame(width: 480)
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: includeHidden) {
      guard selection == nil else { return }
      do {
        let selected = try await plan.selectS3Additions(matching, includingDotFiles: includeHidden)
        try Task.checkCancellation()
        selection = selected
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
    .onDisappear { starting?.cancel() }
    .task(id: checking) {
      guard checking, let selection, review == nil else { return }
      do {
        try await model.validateS3Additions(selection)
        let updates = LatestUpdate<S3ReviewProgress>(spacingMS: 160) { sample in
          if let next = S3ReviewMeter(sample, previous: meter) { meter = next }
        }
        defer { updates.finish() }
        let ready = try await selection.prepare(progress: updates.submit)
        try Task.checkCancellation()
        review = ready
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }
}

extension Manager {
  func validateS3Additions(_ selection: S3AdditionSelection) async throws {
    let storage = selection.storage
    let id = storage.profile.id
    guard bridges[id]?.storage === storage, mounts[id] != nil,
      storage.profile.kind == .s3, storage.profile.canWrite, !storage.profile.usesLocalDisk
    else { throw Failure(L("A pasta mudou. Atualize a comparação."), 412) }
    let origin = try CopyOrigin(self, id: id)
    try origin.requireAvailable(self)
    let folder = try await inspectCopyFolder(selection.local)
    try origin.requireAvailable(self)
    try selection.checkSource(folder)
  }

  func startS3Additions(_ review: ReviewedS3Additions) async throws {
    let selection = review.selection
    try await validateS3Additions(selection)
    let profile = selection.storage.profile
    let id = profile.id
    let display = L("Envio ao S3")
    let control = DownloadControl()
    working[id] = L("Copiando e verificando no S3…")
    copies[id] = CopyJob(
      id: id, path: display, control: control, total: selection.bytes,
      indicatorPaths: selection.items.prefix(256).map(\.key))
    let updates = reviewedUpdates(id, control: control)
    Task {
      defer {
        updates.finish()
        if copies[id]?.control === control {
          copies[id] = nil
          working[id] = nil
        }
      }
      do {
        try await review.send(
          control: control, recordingAt: S3BatchRecord.root, observe: updates.submit)
        remember(L("Envio confirmado") + " · " + profile.name)
      } catch is CancellationError {
        remember(L("Cópia cancelada · ") + profile.name)
      } catch {
        remember(L("Falha na cópia · ") + profile.name)
        alert =
          error.localizedDescription + " "
          + L("Antes de enviar de novo, confira o destino em Recuperação → Lotes do S3.")
      }
    }
  }
}
