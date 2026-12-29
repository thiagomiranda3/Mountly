import MountCore
import SwiftUI

/// A read-only listing session without a bridge, disk image or mount point.
struct RemoteExplorer: View {
  let model: Manager
  let storage: Storage
  let choosingProfile: Bool
  let back: () -> Void
  let choose: @MainActor (String) async throws -> Void
  @StateObject private var pages = ExplorerPages()
  @State private var selection: ExplorerPages.Request?
  private var choosing: Bool { selection != nil }
  private var request: ExplorerPages.Request { pages.request }
  private var root: String {
    [storage.profile.root, request.path].filter { !$0.isEmpty }.joined(separator: "/")
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 11) {
      HStack {
        icon("chevron.backward", L("Voltar"), back)
        Text(L("Explorar sem montar")).font(.headline)
        Spacer()
        Text(storage.profile.kind.label).foregroundStyle(.secondary)
      }
      Divider()
      HStack {
        icon("arrow.up", L("Pasta superior")) { pages.up() }
          .disabled(request.path.isEmpty || request.session == nil)
        Text(root.isEmpty ? "/" : root).lineLimit(1).truncationMode(.head).help(root)
        Spacer()
        icon("arrow.clockwise", L("Atualizar pasta")) {
          pages.refresh(storage)
        }
      }.disabled(choosing)
      Group {
        if let error = pages.error {
          Text(error).foregroundStyle(.orange)
        } else if let result = pages.result {
          if result.items.isEmpty {
            Text(L("Nenhum item encontrado.")).foregroundStyle(.secondary)
          } else {
            ScrollView {
              LazyVStack(spacing: 2) {
                ForEach(result.items, id: \.name) { item in
                  Button {
                    pages.enter(item.name)
                  } label: {
                    HStack {
                      Image(systemName: item.directory ? "folder.fill" : "doc")
                        .foregroundStyle(item.directory ? Color.teal : Color.secondary)
                        .frame(width: 18)
                      Text(item.name).lineLimit(1).truncationMode(.middle)
                      Spacer()
                      if item.directory {
                        Image(systemName: "chevron.right")
                      } else {
                        Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                      }
                    }.frame(height: 26).contentShape(Rectangle())
                  }.buttonStyle(.plain).disabled(!item.directory).help(item.name)
                }
              }
            }.id(request.id)
          }
        } else {
          ProgressView().controlSize(.small)
        }
      }.frame(maxWidth: .infinity).frame(height: 238).disabled(choosing)
      HStack {
        Button(L("Anterior")) { pages.previous() }.disabled(request.cursors.count < 2)
        Spacer()
        Text(String(request.cursors.count)).monospacedDigit()
        Spacer()
        Button(L("Próxima")) { pages.next() }.disabled(pages.result?.next == nil)
      }.controlSize(.small).disabled(choosing)
      Divider()
      Text(
        choosingProfile
          ? L("A pasta terá um perfil separado, inicialmente só para leitura.")
          : L("A escolha altera apenas a pasta desta conexão.")
      )
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Button {
        selection = request
      } label: {
        Text(
          choosing
            ? L("Abrindo conexão…")
            : (choosingProfile ? L("Criar perfil desta pasta…") : L("Usar esta pasta"))
        )
          .frame(maxWidth: .infinity)
      }.buttonStyle(.borderedProminent)
        .disabled(choosing || !pages.canChoose(request, in: storage))
    }.padding(16)
      .onAppear { pages.open(storage, in: model) }
      .onDisappear { pages.close(storage, in: model) }
      .task(id: selection) { [selection] in
        guard let selection else { return }
        defer { if selection == self.selection { self.selection = nil } }
        guard pages.canChoose(selection, in: storage), !Task.isCancelled else { return }
        do {
          try await choose(selection.path)
        } catch is CancellationError {
        } catch {
          pages.failed(error, for: selection)
        }
      }
      .task(id: request) { [request] in await pages.load(request, from: storage) }
  }
}
