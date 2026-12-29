import MountCore
import SwiftUI

struct CopyQueueSection: View {
  @ObservedObject var model: Manager
  @State var query = ""
  @State private var page = 0
  private let pageSize = 3
  private var queue: CopyQueue { model.copyQueue }
  private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func size(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  private func source(_ task: QueuedAdditions) -> String {
    task.source.isEmpty ? task.name : task.name + "/" + task.source
  }

  private func matches(_ task: QueuedAdditions) -> Bool {
    term.isEmpty || source(task).localizedStandardContains(term)
      || (term.contains("/") ? task.target.path : task.target.lastPathComponent)
        .localizedStandardContains(term)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        Label(L("Fila de cópias"), systemImage: "list.number")
          .font(.headline)
        Spacer()
        if queue.running {
          Button(L("Pausar fila")) { model.copyQueue.pause() }
            .help(L("Pausar após a cópia atual"))
        } else if !queue.waiting.isEmpty {
          Button(L("Iniciar fila")) { model.startCopyQueue() }
            .disabled(!term.isEmpty)
        }
      }
      if let active = queue.active {
        HStack {
          Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
          Text(active.target.lastPathComponent).lineLimit(1).truncationMode(.middle)
          Spacer()
          Text(L("Em andamento")).foregroundStyle(.secondary)
        }.font(.callout).help(active.target.path)
      }
      if !queue.waiting.isEmpty {
        HStack {
          Text(L("Na fila") + " · " + String(queue.waiting.count))
          Spacer()
          Text(size(queue.bytes)).monospacedDigit()
        }.font(.caption).foregroundStyle(.secondary)

        if queue.waiting.count > 1 || !query.isEmpty {
          HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(L("Filtrar por volume ou caminho"), text: $query)
              .textFieldStyle(.plain)
              .onChange(of: query) { _, _ in page = 0 }
            if !query.isEmpty {
              icon("xmark.circle.fill", L("Limpar filtro")) { query = "" }
            }
          }
          .padding(.horizontal, 8).frame(height: 26)
          .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        }

        let visible = queue.waiting.indices.filter { matches(queue.waiting[$0]) }
        if visible.isEmpty {
          Text(L("Nenhum item encontrado.")).foregroundStyle(.secondary)
        } else {
          let current = min(page, (visible.count - 1) / pageSize)
          let start = current * pageSize
          let end = min(visible.count, start + pageSize)
          ForEach(visible[start..<end].map { queue.waiting[$0] }) { item in
            if let position = queue.waiting.firstIndex(where: { $0.id == item.id }) {
              row(position, item)
            }
          }
          if visible.count > pageSize {
            HStack {
              Text("\(start + 1)–\(end) / \(visible.count)")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
              Spacer()
              Button(L("Anterior")) { page = current - 1 }.disabled(current == 0)
              Button(L("Próxima")) { page = current + 1 }.disabled(end >= visible.count)
            }.controlSize(.small)
          }
        }
        if !term.isEmpty {
          note(L("Limpe o filtro para iniciar ou reordenar a fila."))
        } else if queue.running {
          note(L("Pausar a fila mantém a cópia atual. Novas tarefas aguardam o próximo início."))
        } else {
          note(
            L(
              "A fila usa a sessão atual. Sair ou desconectar o volume remove as tarefas pendentes."
            ))
        }
      }
    }
    .padding(10)
    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func canMove(_ index: Int, to: Int) -> Bool {
    guard term.isEmpty, queue.waiting.indices.contains(index), queue.waiting.indices.contains(to)
    else { return false }
    return queue.scheduled(queue.waiting[index].id) == queue.scheduled(queue.waiting[to].id)
  }

  private func row(_ index: Int, _ item: QueuedAdditions) -> some View {
    HStack(spacing: 6) {
      Text(String(index + 1))
        .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 18)
      VStack(alignment: .leading, spacing: 3) {
        Text(item.target.lastPathComponent)
          .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
        HStack(spacing: 4) {
          Text(source(item)).lineLimit(1).truncationMode(.middle)
          Text("· " + size(item.bytes)).fixedSize()
        }.font(.caption).foregroundStyle(.secondary)
        if queue.next?.id == item.id {
          Text(L("Conferindo o destino") + "…").font(.caption).foregroundStyle(Color.accentColor)
        } else if queue.running && !queue.scheduled(item.id) {
          Text(L("Próxima rodada")).font(.caption).foregroundStyle(Color.accentColor)
        }
      }
      .help(source(item) + "\n" + item.target.path)
      Spacer(minLength: 2)
      HStack(spacing: 0) {
        icon("chevron.up", L("Mover para cima")) {
          model.copyQueue.move(item.id, earlier: true)
          page = max(index - 1, 0) / pageSize
        }
        .disabled(!canMove(index, to: index - 1))
        icon("chevron.down", L("Mover para baixo")) {
          model.copyQueue.move(item.id, earlier: false)
          page = (index + 1) / pageSize
        }
        .disabled(!canMove(index, to: index + 1))
        icon("xmark", L("Remover da fila")) { model.copyQueue.remove(item.id) }
      }
    }
  }
}
