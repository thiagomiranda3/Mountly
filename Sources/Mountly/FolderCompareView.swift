import MountCore
import SwiftUI

struct FolderCompareView: View {
  @ObservedObject var model: Manager
  @State var left: ComparisonFolder
  let close: () -> Void
  @State private var right: ComparisonFolder?
  @State private var parents = [(ComparisonFolder, ComparisonFolder)]()
  @State private var snapshot: FolderComparison?
  @State private var checked = [String: FolderComparison.State]()
  @State private var checking: FolderComparison.Row?
  @State private var failure: String?
  @State private var offset = 0
  @State private var generation = 0
  private let pageSize = 60

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        icon("chevron.backward", L("Voltar"), close)
        Text(L("Comparar pastas")).font(.headline)
        Spacer()
        if snapshot != nil, let right {
          Button(L("Simular…")) { model.showPreview(from: left, to: right) }
            .controlSize(.small).disabled(checking != nil)
            .help(L("Simular transferência"))
        }
        if !parents.isEmpty {
          icon("arrow.up", L("Pasta superior")) {
            let previous = parents.removeLast()
            left = previous.0
            right = previous.1
            refresh()
          }
        }
        icon("arrow.clockwise", L("Atualizar pasta"), refresh).disabled(right == nil)
      }
      folder("A", left, first: true)
      folder("B", right, first: false)
      Text(L("A lupa lê o conteúdo dos dois arquivos. Pode haver tráfego e custos de rede."))
        .font(.caption).foregroundStyle(.secondary)
      if let failure {
        Text(failure).foregroundStyle(.orange).lineLimit(4)
      }
      if let snapshot {
        let items = snapshot.rows.dropFirst(offset).prefix(pageSize)
        if items.isEmpty { Text(L("Nenhum item encontrado.")).foregroundStyle(.secondary) }
        ScrollView {
          LazyVStack(spacing: 6) {
            ForEach(items) { row in
              HStack {
                Text(row.id).lineLimit(1).truncationMode(.middle).help(row.id)
                Spacer()
                status(checked[row.id] ?? row.state)
                if let pair = snapshot.children(row), let right {
                  icon("folder", L("Comparar subpastas")) {
                    parents.append((left, right))
                    left = pair.0
                    self.right = pair.1
                    refresh()
                  }
                } else if checking?.id == row.id {
                  icon("stop.circle", L("Cancelar")) { checking = nil }
                } else if row.canCheck {
                  icon("magnifyingglass", L("Conferir conteúdo")) {
                    failure = nil
                    checked[row.id] = nil
                    checking = row
                  }.disabled(checking != nil)
                }
              }.frame(height: 24)
            }
          }
        }.frame(height: 212).id(offset)
        if snapshot.rows.count > pageSize {
          HStack {
            Button(L("Anterior")) { offset -= pageSize }.disabled(offset == 0)
            Spacer()
            Text("\(offset + 1)–\(offset + items.count) / \(snapshot.rows.count)").font(.caption)
            Spacer()
            Button(L("Próxima")) { offset += pageSize }.disabled(
              offset + items.count == snapshot.rows.count)
          }.controlSize(.small).disabled(checking != nil)
        }
      } else if right != nil && failure == nil {
        ProgressView().controlSize(.small)
      }
    }
    .task(id: generation) {
      guard let right else { return }
      do {
        let value = try await FolderComparison.load(left, right)
        try Task.checkCancellation()
        snapshot = value
      } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
    .task(id: checking?.id) {
      guard let row = checking, let snapshot else { return }
      do {
        let result = try await snapshot.check(row)
        try Task.checkCancellation()
        checked[row.id] = result
      } catch {
        guard !Task.isCancelled else { return }
        failure = error.localizedDescription
      }
      checking = nil
    }
  }

  func refresh() {
    snapshot = nil
    checking = nil
    checked.removeAll()
    failure = nil
    offset = 0
    generation += 1
  }
  func folder(_ title: String, _ value: ComparisonFolder?, first: Bool) -> some View {
    HStack {
      Text(title).fontWeight(.semibold)
      Text(value?.label ?? L("Escolha a segunda pasta")).lineLimit(1).truncationMode(.head)
        .help(value?.label ?? "")
      Spacer()
      Button(L("Escolher…")) {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let url = picker.url else { return }
        let selected = url.resolvingSymlinksInPath().standardizedFileURL
        Task {
          do {
            let target = try await resolve(selected)
            if first { left = target } else { right = target }
            parents.removeAll()
            refresh()
          } catch { failure = error.localizedDescription }
        }
      }.controlSize(.small)
    }
  }
  func resolve(_ url: URL) async throws -> ComparisonFolder {
    for (id, base) in model.mounts {
      let parts = base.resolvingSymlinksInPath().standardizedFileURL.pathComponents
      guard url.pathComponents.starts(with: parts), let bridge = model.bridges[id] else { continue }
      guard bridge.edits == nil else {
        throw Failure(L("Escolha uma pasta fora do disco de edição."))
      }
      let suffix = url.pathComponents.dropFirst(parts.count).joined(separator: "/")
      let path = suffix.isEmpty ? "" : try await bridge.remotePath(suffix)
      guard model.bridges[id] === bridge else {
        throw Failure(L("A pasta mudou. Atualize a comparação."))
      }
      return .remote(bridge.storage, path)
    }
    return .local(url)
  }
  func status(_ state: FolderComparison.State) -> some View {
    Group {
      switch state {
      case .onlyLeft: Text(L("Só em A")).foregroundStyle(.blue)
      case .onlyRight: Text(L("Só em B")).foregroundStyle(.purple)
      case .different: Text(L("Diferentes")).foregroundStyle(.orange)
      case .identical: Text(L("Idênticos")).foregroundStyle(.teal)
      case .unknown: Text(L("Não conferido")).foregroundStyle(.secondary)
      }
    }.font(.caption)
  }
}
