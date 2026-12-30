import MountCore
import SwiftUI

/// Observes one remote file on demand. Neither a timer nor a refresh
/// of the directory listing should start another lock query.
struct DAVLockView: View {
  let model: Manager
  let id: UUID
  let bridge: Bridge
  let path: String
  let entry: Entry
  let close: () -> Void
  @State private var request: UUID? = UUID()
  @State private var state: DAVLockState?
  @State private var issue: String?
  @State private var checked: Date?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(L("Bloqueio WebDAV")).font(.headline)
        Spacer()
        Button(request == nil ? L("Voltar") : L("Cancelar")) {
          request = nil
          close()
        }
      }
      Text(path).lineLimit(2).truncationMode(.middle).help(path).textSelection(.enabled)
      if let state {
        DAVLockSummary(state: state)
      } else if let issue {
        Label(L("Conferência incompleta"), systemImage: "exclamationmark.triangle").foregroundStyle(
          .orange)
        Text(issue).lineLimit(4).help(issue)
      } else if request != nil {
        ProgressView().controlSize(.small)
      }
      if request == nil {
        HStack {
          Button(L("Conferir novamente")) {
            issue = nil
            checked = nil
            state = nil
            request = UUID()
          }
          Spacer()
          if let checked {
            Text(checked.formatted(date: .omitted, time: .standard))
              .monospacedDigit().font(.caption).foregroundStyle(.secondary)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .task(id: request) { [request] in
      guard let request else { return }
      do {
        let origin = try MountedOrigin(model, id: id)
        guard origin.bridge === bridge else { throw Failure(L("Monte o volume primeiro.")) }
        let result = try await bridge.storage.checkDAVLock(path, entry: entry)
        try origin.requireMounted(model)
        if self.request == request {
          checked = Date()
          state = result
        }
      } catch {
        if !Task.isCancelled && self.request == request { issue = error.localizedDescription }
      }
      if self.request == request { self.request = nil }
    }
    .onDisappear { request = nil }
  }
}

struct DAVLockSummary: View {
  let state: DAVLockState

  private var detail: (title: String, icon: String, color: Color, body: String) {
    switch state {
    case .locked:
      (
        L("Bloqueio ativo"), "lock.fill", .orange,
        L("O servidor informou um bloqueio. Aguarde a liberação antes de enviar sua edição.")
      )
    case .clear:
      (
        L("Sem bloqueio informado"), "lock.open", .teal,
        L(
          "O estado pode mudar. O Mountly confere o arquivo novamente antes de substituir o original."
        )
      )
    case .unsupported:
      (
        L("Consulta sem suporte"), "questionmark.circle", .secondary,
        L(
          "Este servidor não oferece a consulta de bloqueios. As verificações de versão continuam valendo."
        )
      )
    case .incomplete:
      (
        L("Conferência incompleta"), "exclamationmark.triangle", .orange,
        L(
          "O servidor não confirmou o estado do bloqueio. Uma resposta incompleta impede a substituição."
        )
      )
    }
  }

  var body: some View {
    let info = detail
    VStack(alignment: .leading, spacing: 6) {
      Label(info.title, systemImage: info.icon).foregroundStyle(info.color).font(.headline)
      Text(info.body).font(.callout).fixedSize(horizontal: false, vertical: true)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}
