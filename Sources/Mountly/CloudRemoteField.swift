import MountCore
import SwiftUI

/// Opening the editor or typing a name must never start a helper. The request
/// belongs to this field, not to the saved profile or to other connections.
struct CloudRemoteField: View {
  let provider: Provider
  @Binding var name: String
  @Binding var request: UUID?
  @State private var choices: [String]?
  @State private var error: String?

  #if DEBUG
    var probe: CloudRemoteProbe?
  #endif

  private func load() async throws -> [String] {
    #if DEBUG
      if let probe { return try await probe.fetch(provider) }
    #endif
    return try await CloudRemotes.names(for: provider)
  }

  private func select(_ value: String, _ token: UUID) {
    guard request == token,
      choices?.contains(where: { $0.utf8.elementsEqual(value.utf8) }) == true
    else { return }
    name = value
    show(false)
  }

  private var manual: Binding<String> {
    Binding(
      get: { name },
      set: {
        if request != nil { show(false) }
        name = $0
      })
  }

  private func show(_ enabled: Bool) {
    choices = nil
    error = nil
    request = enabled ? UUID() : nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        TextField(L("Nome do remoto no rclone"), text: manual)
        if request == nil {
          Button(L("Escolher…")) { show(true) }
            .help(L("Listar remotos compatíveis neste Mac"))
        } else {
          icon("xmark.circle", L("Fechar")) { show(false) }
        }
      }
      if let token = request {
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 4) {
            Text(String(format: L("Remotos de %@ neste Mac"), provider.label))
              .font(.caption).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            Spacer()
            if choices == nil && error == nil {
              ProgressView().controlSize(.small)
            } else {
              icon("arrow.clockwise", L("Atualizar")) { show(true) }
            }
          }
          if let choices {
            if choices.isEmpty {
              Text(L("Nenhum remoto compatível encontrado.")).font(.callout)
            } else {
              CloudRemoteRows(names: choices, selected: name) { value in
                select(value, token)
              }.id(token)
            }
          } else if let error {
            Text(error).font(.callout).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }.padding(8).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
      }
    }
    #if DEBUG
      .onAppear {
        probe?.name = manual
        probe?.request = $request
        probe?.results = $choices
        probe?.show = show
        probe?.select = select
      }
    #endif
    .task(id: request) { [request, name, provider] in
      guard let request else {
        if self.request == nil {
          choices = nil
          error = nil
        }
        return
      }
      do {
        let found = try await load()
        guard !Task.isCancelled, self.request == request, self.provider == provider,
          self.name.utf8.elementsEqual(name.utf8)
        else { return }
        choices = found
      } catch {
        guard !Task.isCancelled, self.request == request, self.provider == provider,
          self.name.utf8.elementsEqual(name.utf8)
        else { return }
        self.error = error.localizedDescription
      }
    }
    .onChange(of: name) { _, _ in if request != nil { show(false) } }
    .onDisappear { if request != nil { show(false) } }
  }
}

/// Keep the list short inside the editor's single scroll viewport.
struct CloudRemoteRows: View {
  let names: [String]
  let selected: String
  let choose: (String) -> Void
  @State private var filter = ""
  @State private var start = 0
  private static let size = 5

  var body: some View {
    let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    let page = Array(
      names.lazy.filter { query.isEmpty || $0.localizedStandardContains(query) }
        .dropFirst(start).prefix(Self.size + 1))
    VStack(alignment: .leading, spacing: 4) {
      if names.count > Self.size {
        HStack(spacing: 4) {
          TextField(
            L("Filtrar remotos"),
            text: Binding(
              get: { filter },
              set: {
                filter = $0
                start = 0
              })
          )
          .textFieldStyle(.roundedBorder)
          if !filter.isEmpty {
            icon("xmark.circle.fill", L("Limpar filtro")) {
              filter = ""
              start = 0
            }
          }
        }
      }
      if page.isEmpty {
        Text(L("Nenhum remoto compatível encontrado.")).font(.callout)
      }
      ForEach(page.prefix(Self.size), id: \.self) { value in
        Button {
          choose(value)
        } label: {
          HStack {
            Text(verbatim: value).lineLimit(2).truncationMode(.middle)
              .multilineTextAlignment(.leading)
            Spacer()
            if value.utf8.elementsEqual(selected.utf8) {
              Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            }
          }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).help(value)
      }
      if start > 0 || page.count > Self.size {
        HStack {
          Button(L("Anterior")) { start = max(0, start - Self.size) }.disabled(start == 0)
          Spacer()
          Button(L("Próxima")) { start += Self.size }.disabled(page.count <= Self.size)
        }.controlSize(.small)
      }
    }
  }
}
