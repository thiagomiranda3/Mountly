import MountCore
import SwiftUI

/// Freeze the filtered list when opening the sheet. The user must be able
/// to check the actual selection, including parents added for nested files.
struct AdditionReviewView: View {
  let model: Manager
  let plan: TransferPreview
  let matching: [Int]?
  @Environment(\.dismiss) private var dismiss
  @State var selection: AdditionSelection?
  @State var review: ReviewedAdditions?
  @State private var page = 0
  @State private var issue: String?
  @State private var authorized = false
  @State private var enqueueing = false
  @State private var checked = 0
  private let pageSize = 6

  private func size(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(L("Copiar itens novos"), systemImage: "arrow.down.doc")
        .font(.title3.bold())
      Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
        location(L("Origem"), plan.source.label)
        location(L("Destino"), plan.destination.label)
      }.font(.callout)
      if let selection {
        Divider()
        HStack {
          let files =
            selection.files == 1
            ? L("1 arquivo") : String(format: L("%d arquivos"), selection.files)
          let folders =
            selection.folders == 1
            ? L("1 pasta") : String(format: L("%d pastas"), selection.folders)
          Text(files + " · " + folders)
          Spacer()
          Text(size(selection.bytes)).monospacedDigit().foregroundStyle(Color.accentColor)
        }.font(.headline)
        paths(selection)
        Text(
          L(
            "Arquivos existentes serão preservados. Se a operação parar, os itens já salvos ficarão no destino."
          )
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if selection.storage.profile.kind == .crypt {
          Text(L("A cópia e os arquivos temporários no destino ficarão sem criptografia."))
            .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if selection.weakBytes > 0 && !authorized && review == nil {
          Text(
            String(
              format: L(
                "Sem versão forte, a conferência lê %@ agora e novamente ao final da cópia. Pode haver custos de rede."
              ),
              size(selection.weakBytes))
          )
          .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
      }
      if let issue {
        Text(issue).foregroundStyle(.orange).lineLimit(5).textSelection(.enabled)
      }
      HStack {
        Button(L("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if issue == nil {
          if enqueueing {
            ProgressView().controlSize(.small)
          } else if let review {
            Button(L("Pôr na fila")) { enqueueing = true }
              .help(
                L("Inicie a fila em Transferências. As cópias pendentes valem só nesta sessão."))
            Button(L("Copiar novos")) {
              do {
                try model.startAdditions(review)
                dismiss()
                model.transferPreview?.window.close()
              } catch { issue = error.localizedDescription }
            }.buttonStyle(.borderedProminent)
          } else if let selection, selection.weakBytes > 0 && !authorized {
            Button(L("Conferir conteúdo")) { authorized = true }
          } else {
            ProgressView().controlSize(.small)
            Text(checked > 0 ? previewProgress(checked) : L("Conferindo…"))
              .font(.callout).foregroundStyle(.secondary)
          }
        }
      }
    }
    .padding(20)
    .frame(width: 460)
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: enqueueing) {
      guard enqueueing, let review else { return }
      do {
        let ticket = try await review.queued()
        try Task.checkCancellation()
        try model.enqueue(ticket)
        dismiss()
        model.transferPreview?.window.close()
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
    .task(id: authorized) {
      guard review == nil else { return }
      do {
        let selected: AdditionSelection
        if let selection {
          selected = selection
        } else {
          selected = try await plan.selectAdditions(matching)
          try Task.checkCancellation()
          selection = selected
        }
        guard selected.weakBytes == 0 || authorized else { return }
        let ready = try await selected.prepare { current, _ in
          await MainActor.run { checked = current }
        }
        try Task.checkCancellation()
        review = ready
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }

  private func location(_ name: String, _ value: String) -> some View {
    GridRow {
      Text(name).foregroundStyle(.secondary)
      Text(value).lineLimit(1).truncationMode(.middle).help(value).textSelection(.enabled)
    }
  }

  private func paths(_ selection: AdditionSelection) -> some View {
    let start = page * pageSize
    let end = min(start + pageSize, selection.count)
    return VStack(alignment: .leading, spacing: 7) {
      ForEach(selection.paths(start..<end), id: \.self) { name in
        Text(name).lineLimit(1).truncationMode(.middle).help(name).textSelection(.enabled)
      }
      if selection.count > pageSize {
        HStack {
          Text("\(start + 1)–\(end) / \(selection.count)").monospacedDigit().foregroundStyle(
            .secondary)
          Spacer()
          Button(L("Anterior")) { page -= 1 }.disabled(page == 0)
          Button(L("Próxima")) { page += 1 }.disabled(end == selection.count)
        }.controlSize(.small)
      }
    }
    .font(.callout)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(10)
    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
  }
}
