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
  @State private var checked = 0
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
                checked = 0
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
              L("Pausar ou cancelar aguarda o item em curso. O que já foi enviado permanece no S3.")
            )
          }
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
          Text(L("Nenhum item novo selecionado.")).font(.callout).foregroundStyle(.secondary)
        }
      }
      if let issue {
        Text(issue).foregroundStyle(.orange).lineLimit(5).textSelection(.enabled)
      }
      HStack {
        Button(L("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if issue == nil {
          if let review {
            Button(L("Enviar novos")) {
              do {
                try model.startS3Additions(review)
                dismiss()
                model.transferPreview?.window.close()
              } catch { issue = error.localizedDescription }
            }.buttonStyle(.borderedProminent)
          } else if checking || selection == nil {
            ProgressView().controlSize(.small)
            Text(checked > 0 ? previewProgress(checked) : L("Conferindo…"))
              .font(.callout).foregroundStyle(.secondary)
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
    .task(id: checking) {
      guard checking, let selection, review == nil else { return }
      do {
        try model.validateS3Additions(selection)
        let ready = try await selection.prepare { n, _ in
          await MainActor.run { checked = n }
        }
        try Task.checkCancellation()
        review = ready
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }
}

extension Manager {
  func validateS3Additions(_ selection: S3AdditionSelection) throws {
    let storage = selection.storage
    let id = storage.profile.id
    guard bridges[id]?.storage === storage, mounts[id] != nil,
      storage.profile.kind == .s3, storage.profile.canWrite, !storage.profile.usesLocalDisk
    else { throw Failure(L("A pasta mudou. Atualize a comparação."), 412) }
    guard working[id] == nil, copies[id] == nil, secondaryCopies[id] == nil, transfers[id] == nil
    else { throw Failure(L("Volume ocupado.")) }
    try validateCopyFolder(selection.local)
  }

  func startS3Additions(_ review: ReviewedS3Additions) throws {
    let selection = review.selection
    try validateS3Additions(selection)
    let profile = selection.storage.profile
    let id = profile.id
    let display = L("Enviar itens novos ao S3") + " · " + selection.items.count.formatted()
    let control = DownloadControl()
    working[id] = L("Copiando e verificando no S3…")
    copies[id] = CopyJob(
      id: id, path: display, control: control, total: selection.bytes,
      indicatorPaths: selection.items.prefix(256).map(\.key))
    let updates = copyUpdates(id, control: control)
    Task {
      defer {
        updates.finish()
        if copies[id]?.control === control {
          copies[id] = nil
          working[id] = nil
        }
      }
      do {
        try await review.send(control: control, progress: updates.report)
        remember(L("Envio confirmado") + " · " + profile.name)
      } catch is CancellationError {
        remember(L("Cópia cancelada · ") + profile.name)
      } catch {
        remember(L("Falha na cópia · ") + profile.name)
        alert = error.localizedDescription + " " + L("Confira o destino antes de repetir a cópia.")
      }
    }
  }
}
