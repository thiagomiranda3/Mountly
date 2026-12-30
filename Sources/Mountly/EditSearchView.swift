import MountCore
import SwiftUI

struct EditSearchView: View {
  struct Request: Hashable {
    var term = ""
    var offset = 0
    var reload = 0
    var filter = SearchFilter()
    var empty: Bool {
      !filter.active && term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  @State var request = Request()
  @State var page: EditSearchPage?
  @State private var refreshing = false
  @State private var error: String?
  @State private var action: Task<Void, Never>?

  private var current: Bool { model.bridges[id]?.edits === session && model.mounts[id] != nil }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        TextField(
          L("Buscar nome, extensão ou caminho"),
          text: Binding(
            get: { request.term }, set: { request = Request(term: $0, filter: request.filter) })
        ).textFieldStyle(.roundedBorder)
          .onSubmit { request.reload &+= 1 }
        if !request.term.isEmpty || request.filter.active {
          icon("xmark.circle.fill", L("Limpar filtro")) { request = Request() }
            .foregroundStyle(.secondary)
        }
        icon("arrow.clockwise", L("Atualizar")) { request.reload &+= 1 }
          .disabled(request.empty)
      }
      SearchFilterControl(
        filter: Binding(
          get: { request.filter }, set: { request = Request(term: request.term, filter: $0) }))
      if request.empty {
        Text(
          L(
            "Busque no disco de edição, inclusive em arquivos novos ou renomeados. Use / para buscar por caminho."
          )
        )
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      } else if let error {
        Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      } else if let page {
        // Keep the previous panel height during a query without allowing
        // a stale result to reach Finder or the pasteboard.
        VStack(alignment: .leading, spacing: 8) { results(page) }
          .opacity(refreshing ? 0 : 1)
          .disabled(refreshing).accessibilityHidden(refreshing)
          .overlay { if refreshing { ProgressView().controlSize(.small) } }
      } else {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: 44)
      }
    }
    .onChange(of: request) {
      action?.cancel()
      refreshing = !request.empty
      if request.empty { page = nil }
      error = nil
    }
    .onDisappear { action?.cancel() }
    .task(id: request) { [request] in
      guard !request.empty, current else { return }
      do {
        if request.offset == 0 && request.reload == 0 {
          try await Task.sleep(for: .milliseconds(200))
        }
        let slice = try await session.searchDisk(
          request.term, skip: request.offset, filter: request.filter)
        guard !Task.isCancelled, self.request == request, current else { return }
        if request.offset != 0 && slice.rows.isEmpty {
          self.request.offset = 0
          return
        }
        page = slice
        refreshing = false
      } catch {
        guard !Task.isCancelled, self.request == request, current else { return }
        refreshing = false
        self.error = error.localizedDescription
      }
    }
  }

  @ViewBuilder private func results(_ page: EditSearchPage) -> some View {
    HStack {
      Text(L("Busca local às ") + page.checkedAt.formatted(date: .omitted, time: .standard))
      Spacer()
      if request.offset > 0 || page.more {
        Text("\(request.offset+1)–\(request.offset+page.rows.count)").monospacedDigit()
      } else if !page.rows.isEmpty {
        Text(page.rows.count == 1 ? L("1 item") : String(format: L("%d itens"), page.rows.count))
      }
    }.font(.caption).foregroundStyle(.secondary)
    if page.rows.isEmpty {
      Text(L("Nenhum item encontrado.")).foregroundStyle(.secondary)
    } else {
      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(page.rows) { hit in
            Button {
              select(hit)
            } label: {
              HStack(spacing: 6) {
                Image(systemName: hit.directory ? "folder.fill" : "doc")
                  .foregroundStyle(hit.directory ? Color.teal : .secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                  Text(verbatim: hit.name).lineLimit(1).truncationMode(.middle)
                  Text(verbatim: "/" + hit.parent).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if !hit.directory {
                  Text(ByteCountFormatter.string(fromByteCount: hit.size, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
                }
              }.frame(height: 34).contentShape(Rectangle())
            }.buttonStyle(.plain).help(hit.path)
              .accessibilityHint(L("Mostrar no Finder"))
              .contextMenu {
                Button(L("Mostrar no Finder")) { select(hit) }
                Button(L("Copiar caminho local")) { select(hit, copy: true) }
              }
          }
        }
      }.frame(height: min(196, CGFloat(page.rows.count * 38 - 4))).id(request)
        .scrollBounceBehavior(.basedOnSize)
    }
    if request.offset > 0 || page.more {
      HStack {
        Button(L("Anterior")) { request.offset = max(0, request.offset - EditSearchPage.limit) }
          .disabled(request.offset == 0)
        Spacer()
        Button(L("Próxima")) { request.offset += EditSearchPage.limit }.disabled(!page.more)
      }.controlSize(.small)
    }
  }

  private func select(_ hit: EditSearchPage.Hit, copy: Bool = false) {
    guard current, !refreshing else { return }
    action?.cancel()
    action = Task { [request] in
      do {
        let url = try await session.localURL(for: hit)
        guard current, !Task.isCancelled, self.request == request else { return }
        if copy {
          NSPasteboard.general.clearContents()
          if !NSPasteboard.general.setString(url.path, forType: .string) {
            model.alert = L("Não foi possível copiar o caminho.")
          }
        } else {
          NSWorkspace.shared.activateFileViewerSelecting([url])
        }
      } catch {
        guard current, !Task.isCancelled, self.request == request else { return }
        self.error = error.localizedDescription
      }
    }
  }
}
