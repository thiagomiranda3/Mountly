import MountCore
import SwiftUI

struct ServerReport {
  var entries: [EditSession.Proposal]
  var conflicts: Int { entries.lazy.filter { $0.difference == .conflict }.count }
}

extension Manager {
  func verifyServer(_ id: UUID) {
    guard let session = bridges[id]?.edits, working[id] == nil, copies[id] == nil else { return }
    reports[id] = nil
    working[id] = L("Comparando versões…")
    serverJobs[id] = Task {
      defer {
        working[id] = nil
        serverJobs[id] = nil
      }
      do {
        let entries = try await session.compareServer { [weak self] done, total in
          await self?.checkProgress(id, done, total)
        }
        guard bridges[id]?.edits === session else { return }
        let ordered =
          entries.filter { $0.difference == .conflict }
          + entries.filter { $0.difference != .conflict }
        reports[id] = ServerReport(entries: ordered)
        Self.defaults.set(Date(), forKey: "checked-" + id.uuidString)
        remember(L("Verificação concluída") + " · " + String(entries.count))
      } catch is CancellationError { return } catch { alert = error.localizedDescription }
    }
  }
  private func checkProgress(_ id: UUID, _ done: Int, _ total: Int) {
    working[id] = L("Comparando versões…") + " \(done)/\(total)"
  }

  func applyServer(_ id: UUID, item: EditSession.Proposal, action: EditSession.Resolution) {
    guard let session = bridges[id]?.edits, working[id] == nil, copies[id] == nil,
      reports[id]?.entries.contains(where: { $0.id == item.id }) == true
    else { return }
    if case .watching = automaticStatus[id] { automatic[id]?.pause() }
    working[id] = L("Aplicando alteração…")
    Task {
      defer {
        working[id] = nil
        refreshPending()
      }
      do {
        if action == .send, let size = item.localSize {
          try await sendingEdit(id, path: item.path, size: size) { report in
            try await session.resolve(item, as: action, progress: report)
          }
        } else {
          try await session.resolve(item, as: action)
        }
        reports[id]?.entries.removeAll { $0.id == item.id }
        remember(action.title + " · " + item.path)
      } catch {
        reports[id] = nil
        alert = error.localizedDescription
      }
    }
  }
}

extension EditSession.Difference {
  fileprivate var label: String {
    switch self {
    case .receive: L("Mudou no servidor")
    case .send: L("Mudou neste Mac")
    case .conflict: L("Conflito")
    case .identical: L("Mesmo conteúdo")
    case .localMissing: L("Ausente no Mac")
    case .remoteMissing: L("Ausente no servidor")
    case .folderHere: L("Pasta só no Mac")
    case .folderThere: L("Pasta só no servidor")
    }
  }
  fileprivate var choices: [EditSession.Resolution] {
    switch self {
    case .receive, .localMissing: [.receive]
    case .send, .remoteMissing: [.send]
    case .conflict: [.both, .receive, .send]
    case .identical: [.acknowledge]
    case .folderHere: [.makeRemoteFolder]
    case .folderThere: [.makeLocalFolder]
    }
  }
}
extension EditSession.Proposal {
  fileprivate var choices: [EditSession.Resolution] {
    if metadata.isEmpty { return difference.choices }
    switch difference {
    case .receive: return [.both]
    case .conflict: return [.both, .send]
    default: return difference.choices
    }
  }
}

extension EditSession.Resolution {
  fileprivate var title: String {
    switch self {
    case .receive: L("Usar versão do servidor")
    case .send: L("Enviar versão do Mac")
    case .both: L("Manter ambas no Mac")
    case .acknowledge: L("Confirmar versão comum")
    case .makeLocalFolder: L("Criar pasta no Mac")
    case .makeRemoteFolder: L("Criar pasta no servidor")
    }
  }
}

struct ServerReview: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  @State private var selection: EditSession.Proposal?
  @State private var action = EditSession.Resolution.receive
  @State private var confirmation = false
  @State private var query = ""
  @State private var space: Int64?
  @State private var recovery = false
  private var busy: Bool { model.working[id] != nil || model.copies[id] != nil }
  private var last: Date? { Manager.defaults.object(forKey: "checked-" + id.uuidString) as? Date }
  private func size(_ n: Int64?) -> String {
    n.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
  }

  var body: some View {
    if recovery {
      RecoveryList(model: model, session: session, id: id) { recovery = false }
    } else {
      server
    }
  }
  private var server: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        if let working = model.working[id] {
          Text(working).lineLimit(1)
          Spacer()
          if model.serverJobs[id] != nil {
            Button(L("Cancelar")) { model.serverJobs[id]?.cancel() }
          }
        } else {
          Button(L("Verificar servidor")) { model.verifyServer(id) }
            .buttonStyle(.borderedProminent).disabled(busy)
          Spacer()
          if let last {
            Text(last.formatted(date: .numeric, time: .shortened)).font(.caption).foregroundStyle(
              .secondary)
          }
        }
      }
      if let report = model.reports[id] {
        if report.entries.isEmpty {
          Label(L("Sem diferenças na última verificação."), systemImage: "checkmark.circle")
        } else {
          HStack {
            TextField(L("Filtrar por nome"), text: $query).textFieldStyle(.roundedBorder)
            Text(L("Conflitos") + " · " + String(report.conflicts)).foregroundStyle(
              report.conflicts > 0 ? Color.orange : .secondary)
          }
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
              ForEach(
                report.entries.filter {
                  query.isEmpty || $0.path.localizedCaseInsensitiveContains(query)
                }
              ) { item in
                HStack {
                  VStack(alignment: .leading, spacing: 3) {
                    Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
                    if let move = item.possibleMove {
                      Text(L("Possível mudança de nome") + " · " + move).lineLimit(1)
                        .truncationMode(.middle).font(.caption).help(move)
                    }
                    Text(item.difference.label).font(.caption).foregroundStyle(
                      item.difference == .conflict ? Color.orange : .teal)
                    Text(
                      "Mac " + size(item.localSize) + " · " + L("Servidor") + " "
                        + size(item.remoteSize)
                    ).font(.caption2).foregroundStyle(.secondary)
                  }
                  Spacer()
                  Menu(L("Revisar")) {
                    ForEach(item.choices.indices, id: \.self) { index in
                      let option = item.choices[index]
                      Button(option.title) {
                        selection = item
                        action = option
                        confirmation = true
                      }
                    }
                  }.fixedSize().disabled(busy)
                }
                Divider()
              }
            }
          }.frame(height: 195)
          HStack {
            Text(String(report.entries.count) + " · " + L("Prévia da última verificação")).font(
              .caption
            ).foregroundStyle(.secondary)
            Spacer()
            Button(L("Fechar prévia")) { model.reports[id] = nil }.controlSize(.small)
          }
        }
      } else {
        Text(
          L(
            "Prepare o disco em Uso offline. A verificação pode ler todos os arquivos do servidor. Nada será enviado ou substituído durante a comparação."
          )
        )
        .font(.callout).fixedSize(horizontal: false, vertical: true)
      }
      Toggle(
        L("Verificar ao montar e reconectar"),
        isOn: Binding(
          get: { Manager.defaults.bool(forKey: "compare-" + id.uuidString) },
          set: {
            Manager.defaults.set($0, forKey: "compare-" + id.uuidString)
            model.objectWillChange.send()
          })
      )
      .font(.caption)
      HStack {
        Button(L("Reconectar")) { Task { await model.reconnect(id) } }.disabled(busy).controlSize(
          .small)
        Spacer()
        Button(L("Cópias de recuperação")) { recovery = true }.controlSize(.small).disabled(busy)
      }
      if let space {
        Text(L("No Mac") + " · " + size(space)).font(.caption).foregroundStyle(.secondary)
      }
    }
    .task(id: busy) { if !busy { space = try? await session.diskUsage() } }
    .confirmationDialog(action.title, isPresented: $confirmation, titleVisibility: .visible) {
      Button(action.title) {
        if let selection { model.applyServer(id, item: selection, action: action) }
      }
      Button(L("Cancelar"), role: .cancel) {}
    } message: {
      Text(
        (selection?.path ?? "") + "\n"
          + L(
            "Feche o documento antes de continuar. Uma substituição guarda uma cópia de recuperação no Mac. O envio automático ficará pausado."
          )
          + (action == .send && selection?.metadata.isEmpty == false
            ? "\n" + (selection?.metadata.uploadWarning ?? "") : ""))
    }
  }
}

struct RecoveryList: View {
  @ObservedObject var model: Manager
  let session: EditSession
  let id: UUID
  let back: () -> Void
  @State var items = [EditSession.RecoveryCopy]()
  @State private var selected: EditSession.RecoveryCopy?
  @State private var removing = false
  @State private var loading = false

  private func refresh() async {
    loading = true
    defer { loading = false }
    do { items = try await session.recoveryCopies() } catch is CancellationError { return } catch {
      model.alert = error.localizedDescription
    }
  }
  private func export(_ item: EditSession.RecoveryCopy) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = String(item.path.split(separator: "/").last ?? "Copy")
    guard panel.runModal() == .OK, let dest = panel.url, model.working[id] == nil else { return }
    model.working[id] = L("Salvando cópia…")
    Task {
      defer { model.working[id] = nil }
      do {
        try await session.exportCopy(item, to: dest)
        NSWorkspace.shared.activateFileViewerSelecting([dest])
      } catch { model.alert = error.localizedDescription }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        icon("chevron.backward", L("Voltar"), back)
        Text(L("Cópias de recuperação")).font(.headline)
        Spacer()
        icon("folder", L("Mostrar no Finder")) { NSWorkspace.shared.open(session.recoveryFolder) }
          .disabled(items.isEmpty)
      }
      Text(
        L(
          "Versões guardadas antes de substituir arquivos. Remover uma cópia não altera o documento nem o servidor."
        )
      )
      .font(.callout).fixedSize(horizontal: false, vertical: true)
      if loading {
        ProgressView().controlSize(.small)
      } else if items.isEmpty {
        Text(L("Nenhuma cópia de recuperação.")).foregroundStyle(.secondary)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
              VStack(alignment: .leading, spacing: 4) {
                Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
                Text(
                  (item.local ? "Mac" : L("Servidor")) + " · "
                    + item.time.formatted(date: .numeric, time: .shortened) + " · "
                    + ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
                ).font(.caption).foregroundStyle(.secondary)
                HStack {
                  Button(L("Salvar cópia…")) { export(item) }.controlSize(.small)
                  Spacer()
                  icon("trash", L("Mover para o Lixo")) {
                    selected = item
                    removing = true
                  }
                }
              }
              Divider()
            }
          }
        }.frame(height: 240)
      }
      if let message = model.working[id] { Text(message).font(.caption) }
    }
    .disabled(model.working[id] != nil || model.copies[id] != nil)
    .task { await refresh() }
    .confirmationDialog(
      L("Mover esta cópia de recuperação para o Lixo?"), isPresented: $removing,
      titleVisibility: .visible
    ) {
      Button(L("Mover para o Lixo"), role: .destructive) {
        guard let selected else { return }
        Task {
          do {
            try await session.trashCopy(selected)
            await refresh()
          } catch { model.alert = error.localizedDescription }
        }
      }
      Button(L("Cancelar"), role: .cancel) {}
    } message: {
      Text(selected?.path ?? "")
    }
  }
}
