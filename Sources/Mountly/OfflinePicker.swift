import MountCore
import SwiftUI

/// Use the original image only. A path currently visible in the exFAT shadow
/// can refer to different original sectors after a local move.
struct OfflinePicker: View {
  let bridge: Bridge
  @State var selected: Set<String>
  let cancel: () -> Void
  let apply: (Set<String>) -> Void
  private struct Query: Hashable {
    var folder = ""
    var skip = 0
    var filter = ""
    var type = SearchFilter()
  }
  @State private var query = Query()
  @State private var page: SearchPage?
  @State private var loaded: Query?
  @State private var error: String?

  private var folderSelected: Bool {
    var parts = query.folder.remoteParts
    while !parts.isEmpty {
      if selected.contains(parts.joined(separator: "/")) { return true }
      parts.removeLast()
    }
    return false
  }

  var body: some View {
    let inherited = folderSelected
    VStack(alignment: .leading, spacing: 8) {
      Text(L("Originais do disco")).font(.headline)
      HStack {
        icon("arrow.up", L("Pasta superior")) {
          query = Query(
            folder: query.folder.remoteParent)
        }.disabled(query.folder.isEmpty)
        Text("/" + query.folder).lineLimit(1).truncationMode(.head)
        Spacer()
        Button(L("Limpar")) { selected.removeAll() }.disabled(selected.isEmpty)
      }
      TextField(
        L("Buscar nesta pasta"),
        text: Binding(
          get: { query.filter },
          set: {
            query.filter = $0
            query.skip = 0
          })
      ).textFieldStyle(.roundedBorder)
      SearchFilterControl(
        filter: Binding(
          get: { query.type },
          set: {
            query.type = $0; query.skip = 0
          }))
      if let error { Text(error).foregroundStyle(.orange) }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 4) {
          if let page, loaded == query {
            if page.entries.isEmpty { Text(L("Nenhum item encontrado.")) }
            ForEach(page.rows(in: query.folder)) { hit in
              HStack {
                Toggle(
                  hit.item.name,
                  isOn: Binding(
                    get: { inherited || selected.contains(hit.id) },
                    set: { on in
                      if on { selected.insert(hit.id) } else { selected.remove(hit.id) }
                    }
                  )
                ).toggleStyle(.checkbox).disabled(inherited).lineLimit(1).truncationMode(.middle)
                  .help(hit.id)
                Spacer()
                if hit.item.directory {
                  icon("folder", L("Abrir pasta")) { query = Query(folder: hit.id) }
                } else {
                  Text(ByteCountFormatter.string(fromByteCount: hit.item.size, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
                }
              }.frame(height: 24)
            }
          }
        }
      }.frame(height: 154).id(query)
      HStack {
        Button(L("Anterior")) { query.skip = max(0, query.skip - 60) }.disabled(query.skip == 0)
        Spacer()
        Text(L("Seleção") + " · " + String(selected.count)).monospacedDigit()
        Spacer()
        Button(L("Próxima")) { query.skip += 60 }.disabled(loaded != query || page?.more != true)
      }.controlSize(.small)
      Text(L("Marcar uma pasta inclui todos os seus arquivos e subpastas."))
        .font(.caption).foregroundStyle(.secondary)
      HStack {
        Button(L("Cancelar"), action: cancel)
        Spacer()
        Button(L("Calcular espaço")) { apply(selected) }
          .buttonStyle(.borderedProminent).disabled(selected.isEmpty)
      }
    }.task(id: query) { [query] in
      page = nil
      error = nil
      do {
        guard bridge.isLocal && bridge.edits != nil else {
          throw Failure(L("Operação indisponível."))
        }
        if !query.filter.isEmpty || !query.type.fileExtension.isEmpty {
          try await Task.sleep(for: .milliseconds(160))
        }
        let result = try await bridge.search(
          query.folder, query: query.filter, skip: query.skip, filter: query.type)
        guard !Task.isCancelled, self.query == query else { return }
        loaded = query
        page = result
      } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
  }
}
