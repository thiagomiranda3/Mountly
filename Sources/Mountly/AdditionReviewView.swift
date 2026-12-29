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
  @State private var issue: String?
  @State private var authorized = false
  @State private var starting: Task<Void, Never>?
  @State private var checked = 0

  private func confirm(_ review: ReviewedAdditions, queued: Bool) {
    guard starting == nil else { return }
    let preview = model.transferPreview
    starting = Task {
      defer { starting = nil }
      do {
        if queued {
          let ticket = try await review.queued()
          try Task.checkCancellation()
          try await model.enqueue(ticket)
        } else {
          try await model.startAdditions(review)
        }
        dismiss()
        if model.transferPreview === preview { preview?.window.close() }
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }

  private func size(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(L("Copiar itens novos"), systemImage: "arrow.down.doc")
        .font(.title3.bold())
      AdditionLocations(source: plan.source.label, destination: plan.destination.label)
      if let selection {
        AdditionSummary(
          files: selection.files, folders: selection.folders, bytes: selection.bytes,
          paths: selection.paths)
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
        Button(L("Cancelar")) {
          starting?.cancel(); dismiss()
        }.keyboardShortcut(.cancelAction)
        Spacer()
        if issue == nil {
          if starting != nil {
            ProgressView().controlSize(.small)
          } else if let review {
            Button(L("Pôr na fila")) { confirm(review, queued: true) }
              .help(
                L("Inicie a fila em Transferências. As cópias pendentes valem só nesta sessão."))
            Button(L("Copiar novos")) {
              confirm(review, queued: false)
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
    .onDisappear { starting?.cancel() }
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

}

struct AdditionLocations: View {
  let source: String
  let destination: String
  var body: some View {
    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
      location(L("Origem"), source)
      location(L("Destino"), destination)
    }.font(.callout)
  }

  private func location(_ name: String, _ value: String) -> some View {
    GridRow {
      Text(name).foregroundStyle(.secondary)
      Text(value).lineLimit(1).truncationMode(.middle).help(value).textSelection(.enabled)
    }
  }
}

/// Materialize at most one page. Selection changes must reset the page.
struct AdditionSummary: View {
  let files: Int
  let folders: Int
  let bytes: Int64
  let paths: (Range<Int>) -> [String]
  @State private var page = 0
  private let pageSize = 6

  var body: some View {
    let count = files + folders
    let start = min(page * pageSize, count)
    let end = min(start + pageSize, count)
    Divider()
    HStack {
      let fileCount = files == 1 ? L("1 arquivo") : String(format: L("%d arquivos"), files)
      let folderCount = folders == 1 ? L("1 pasta") : String(format: L("%d pastas"), folders)
      Text(fileCount + " · " + folderCount)
      Spacer()
      Text(bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        .monospacedDigit().foregroundStyle(Color.accentColor)
    }.font(.headline)
    if count > 0 {
      VStack(alignment: .leading, spacing: 7) {
        ForEach(paths(start..<end), id: \.self) { name in
          Text(name).lineLimit(1).truncationMode(.middle).help(name).textSelection(.enabled)
        }
        if count > pageSize {
          HStack {
            Text("\(start + 1)–\(end) / \(count)").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button(L("Anterior")) { page -= 1 }.disabled(page == 0)
            Button(L("Próxima")) { page += 1 }.disabled(end == count)
          }.controlSize(.small)
        }
      }
      .font(.callout)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(10)
      .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
  }
}
