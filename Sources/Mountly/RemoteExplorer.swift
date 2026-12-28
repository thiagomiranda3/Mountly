import MountCore
import SwiftUI

/// A read-only listing session without a bridge, disk image or mount point.
struct RemoteExplorer: View {
  let storage: Storage
  let choosingProfile: Bool
  let back: () -> Void
  let choose: (String) throws -> Void
  private struct Request: Equatable {
    var path = ""
    var cursors = [""]
    var reload = 0
  }
  @State private var request = Request()
  @State private var loaded: Request?
  @State private var result: BrowsePage?
  @State private var error: String?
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
        icon("arrow.up", L("Pasta superior")) {
          request = Request(
            path: request.path.split(separator: "/").dropLast().joined(separator: "/"))
        }.disabled(request.path.isEmpty)
        Text(root.isEmpty ? "/" : root).lineLimit(1).truncationMode(.head).help(root)
        Spacer()
        icon("arrow.clockwise", L("Atualizar pasta")) {
          storage.refresh()
          request = Request(path: request.path, reload: request.reload + 1)
        }
      }
      Group {
        if let error {
          Text(error).foregroundStyle(.orange)
        } else if loaded == request, let result {
          if result.items.isEmpty {
            Text(L("Nenhum item encontrado.")).foregroundStyle(.secondary)
          } else {
            ScrollView {
              LazyVStack(spacing: 2) {
                ForEach(result.items, id: \.name) { item in
                  Button {
                    request = Request(path: request.path.appendingRemote(item.name))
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
            }.id(request.path + String(request.cursors.count))
          }
        } else {
          ProgressView().controlSize(.small)
        }
      }.frame(maxWidth: .infinity).frame(height: 238)
      HStack {
        Button(L("Anterior")) { request.cursors.removeLast() }.disabled(request.cursors.count < 2)
        Spacer()
        Text(String(request.cursors.count)).monospacedDigit()
        Spacer()
        Button(L("Próxima")) {
          if let cursor = result?.next { request.cursors.append(cursor) }
        }.disabled(loaded != request || result?.next == nil)
      }.controlSize(.small)
      Divider()
      Text(
        choosingProfile
          ? L("A pasta terá um perfil separado, inicialmente só para leitura.")
          : L("A escolha altera apenas a pasta desta conexão.")
      )
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Button {
        do { try choose(request.path) } catch { self.error = error.localizedDescription }
      } label: {
        Text(choosingProfile ? L("Criar perfil desta pasta…") : L("Usar esta pasta"))
          .frame(maxWidth: .infinity)
      }.buttonStyle(.borderedProminent)
        .disabled(request.path.isEmpty || loaded != request || error != nil)
    }.padding(16)
      .task(id: request) { [request] in
        error = nil
        result = nil
        do {
          let page = try await storage.browse(request.path, cursor: request.cursors.last ?? "")
          try Task.checkCancellation()
          guard self.request == request else { return }
          if let next = page.next, request.cursors.contains(next) {
            throw Failure(L("Página repetida."))
          }
          result = page
          loaded = request
        } catch {
          if !Task.isCancelled && self.request == request {
            self.error = error.localizedDescription
          }
        }
      }
      .onDisappear { storage.resetSession() }
  }
}
