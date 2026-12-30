import MountCore
import SwiftUI

/// No timer or background discovery. The catalog is opened by the button
/// in OfflinePane, and an item only changes the selection in that pane.
struct OfflineSelectionsPane: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  let selection: Set<String>?
  let dismiss: () -> Void
  let choose: () -> Void
  let apply: (SavedOfflineSelection, Set<String>) -> Void
  let removed: (SavedOfflineSelection) -> Void

  private enum Action {
    case load
    case save(String)
    case open(SavedOfflineSelection)
    case remove(SavedOfflineSelection)
  }

  @State private var action: Action = .load
  @State private var request: UUID? = UUID()
  @State private var catalog: SavedOfflineSelections?
  @State private var confirming: SavedOfflineSelection?
  @State private var name = ""
  @State private var issue: String?
  private var busy: Bool { model.working[id] != nil || model.copies[id] != nil }

  private func start(_ operation: Action) {
    guard request == nil, !busy else { return }
    confirming = nil
    issue = nil
    action = operation
    request = UUID()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(L("Seleções salvas"), systemImage: "bookmark").font(.headline)
        Spacer()
        Button(L("Voltar")) {
          request = nil
          dismiss()
        }
      }
      if let confirming {
        OfflineSelectionRemoval(
          item: confirming, cancel: { self.confirming = nil },
          remove: { start(.remove(confirming)) }
        ).disabled(busy)
      } else if request != nil {
        ProgressView().controlSize(.small).accessibilityLabel(L("Seleções salvas"))
      } else {
        if let issue {
          Text(issue).font(.callout).foregroundStyle(.orange)
          Button(L("Recarregar")) { start(.load) }.disabled(busy)
        }
        if let catalog {
          OfflineSelectionLibrary(
            catalog: catalog, selectionCount: selection?.count,
            name: $name, save: { start(.save(name)) }, choose: choose,
            use: { start(.open($0)) }, remove: { confirming = $0 }
          )
          .disabled(busy)
        }
      }
    }
    .task(id: request) { [request, action] in
      guard let request else { return }
      defer { if self.request == request { self.request = nil } }
      do {
        let origin = try MountedOrigin(model, id: id)
        guard origin.bridge?.edits === session else { throw Failure(L("Monte o volume primeiro.")) }
        @MainActor func check() throws {
          try origin.requireMounted(model)
          guard self.request == request else { throw CancellationError() }
        }
        try check()
        switch action {
        case .load: break
        case .save(let label):
          guard let selection else { return }
          let saved = try await session.saveOfflineSelection(name: label, paths: selection)
          try check()
          apply(saved, selection)
          return
        case .open(let item):
          let paths = try await session.openOfflineSelection(item)
          try check()
          apply(item, paths)
          return
        case .remove(let item):
          try await session.removeOfflineSelection(item)
          if model.mountCheck(id).reference == item.reference { model.setMountCheck(id, to: .off) }
          try check()
          removed(item)
          catalog = nil
        }
        let latest = try await session.savedOfflineSelections()
        try check()
        catalog = latest
      } catch {
        if !Task.isCancelled && self.request == request { issue = error.localizedDescription }
      }
    }
    .onAppear {
      if catalog == nil && request == nil && issue == nil {
        action = .load
        request = UUID()
      }
    }
    .onDisappear { request = nil }
  }
}

struct OfflineSelectionLibrary: View {
  let catalog: SavedOfflineSelections
  let selectionCount: Int?
  @Binding var name: String
  let save: () -> Void
  let choose: () -> Void
  let use: (SavedOfflineSelection) -> Void
  let remove: (SavedOfflineSelection) -> Void
  @State private var index = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let selectionCount {
        HStack {
          TextField(L("Nome da seleção"), text: $name).textFieldStyle(.roundedBorder)
            .accessibilityLabel(L("Nome da seleção"))
          Button(L("Salvar"), action: save)
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        Text(L("Itens selecionados") + " · " + selectionCount.formatted())
          .font(.caption).foregroundStyle(.secondary)
      } else {
        Button(L("Escolher arquivos e pastas…"), action: choose)
      }
      Divider()
      if catalog.items.isEmpty {
        Text(L("Nenhuma seleção salva neste disco.")).foregroundStyle(.secondary)
      } else {
        let limit = 4
        let page = min(index, (catalog.items.count - 1) / limit)
        let results = catalog.items.dropFirst(page * limit).prefix(limit)
        ForEach(results) { item in
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
              Text(verbatim: item.name).lineLimit(2).truncationMode(.middle).help(item.name)
              HStack(spacing: 10) {
                Label(item.files.formatted(), systemImage: "doc")
                  .accessibilityLabel(L("Arquivos") + " " + item.files.formatted())
                Label(item.folders.formatted(), systemImage: "folder")
                  .accessibilityLabel(L("Pastas") + " " + item.folders.formatted())
              }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            Button(L("Usar")) { use(item) }
              .accessibilityLabel(L("Usar seleção") + " " + item.name)
            icon("trash", L("Remover seleção") + " " + item.name) { remove(item) }
          }
        }
        if catalog.items.count > limit {
          RecoveryPageControls(
            index: page, total: catalog.items.count, limit: limit, count: results.count
          ) { index = $0 }
        }
      }
      if catalog.unreadable > 0 {
        Text(L("Seleções que não puderam ser conferidas") + " · " + catalog.unreadable.formatted())
          .font(.caption).foregroundStyle(.orange)
      }
      Text(
        L("As listas ficam neste Mac. Usar uma seleção recalcula o espaço sem iniciar o download.")
      )
      .font(.caption).foregroundStyle(.secondary)
    }
  }
}

struct OfflineSelectionRemoval: View {
  let item: SavedOfflineSelection
  let cancel: () -> Void
  let remove: () -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("Remover esta seleção?")).font(.headline)
      Text(verbatim: item.name).lineLimit(2).truncationMode(.middle).help(item.name)
      Text(
        L(
          "Só a lista será removida. Os originais, os rascunhos e os arquivos do servidor serão mantidos."
        ))
      HStack {
        Button(L("Cancelar"), action: cancel)
        Spacer()
        Button(L("Remover seleção"), role: .destructive, action: remove)
      }
    }
  }
}
