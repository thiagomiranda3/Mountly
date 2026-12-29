import MountCore
import SwiftUI

struct OriginalRecoveryView: View {
  @ObservedObject var model: Manager
  let session: EditSession
  let id: UUID
  @Environment(\.dismiss) private var dismiss
  @State private var query = ""
  @State private var names = [String]()
  @State private var message: String?
  @State private var task: Task<Void, Never>?

  private func export(_ path: String) {
    guard let origin = try? CopyOrigin(model, id: id), origin.bridge.edits === session else {
      return
    }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = path.remoteName ?? "Copy"
    guard panel.runModal() == .OK, let file = panel.url, model.working[id] == nil,
      model.copies[id] == nil, model.bridges[id]?.edits === session
    else { return }
    model.working[id] = L("Salvando cópia…")
    task = Task {
      defer {
        model.working[id] = nil
        task = nil
      }
      do {
        try await origin.checkExport(model, file: file, edits: session, phase: L("Salvando cópia…"))
        try await session.exportOriginal(path, to: file)
        NSWorkspace.shared.activateFileViewerSelecting([file])
        dismiss()
      } catch is CancellationError {} catch { message = error.localizedDescription }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(L("Originais do disco")).font(.headline)
      Text(
        L(
          "O índice inclui arquivos apagados. Só é possível salvar os originais já preparados neste Mac. A busca não acessa o servidor."
        )
      )
      .fixedSize(horizontal: false, vertical: true)
      TextField(L("Filtrar por nome"), text: $query).textFieldStyle(.roundedBorder)
        .disabled(task != nil)
      ScrollView {
        LazyVStack(spacing: 8) {
          ForEach(names.prefix(64), id: \.self) { name in
            HStack {
              Text(verbatim: name).lineLimit(1).truncationMode(.middle).help(name)
              Spacer()
              Button(L("Salvar cópia…")) { export(name) }.controlSize(.small)
            }
          }
          if names.count > 64 { Text(L("Refine a busca para ver outros arquivos.")) }
        }
      }.frame(height: 210).disabled(
        task != nil || model.working[id] != nil || model.copies[id] != nil)
      if let message {
        Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        if task != nil {
          ProgressView().controlSize(.small)
          Button(L("Cancelar")) { task?.cancel() }
        }
        Spacer()
        Button(L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(task != nil)
      }
    }.padding(18).frame(width: 420).interactiveDismissDisabled(task != nil)
      .task(id: query) {
        names = []
        message = nil
        do {
          if !query.isEmpty { try await Task.sleep(for: .milliseconds(225)) }
          let result = try await session.originalNames(matching: query)
          try Task.checkCancellation()
          names = result
        } catch is CancellationError {} catch { message = error.localizedDescription }
      }
  }
}
