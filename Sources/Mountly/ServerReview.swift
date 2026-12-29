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
        refreshPending(id)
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

struct CancelRecovery: View {
  @ObservedObject var model: Manager
  let id: UUID

  var body: some View {
    if let job = model.recoveryJobs[id] {
      Button(job.isCancelled ? L("Cancelando…") : L("Cancelar")) { model.cancelRecovery(id) }
        .controlSize(.small).disabled(job.isCancelled)
    }
  }
}

struct RecoveryList: View {
  @ObservedObject var model: Manager
  let session: EditSession
  let id: UUID
  let back: () -> Void
  @State var items = [EditSession.RecoveryCopy]()
  private struct Removal {
    let origin: CopyOrigin
    let item: EditSession.RecoveryCopy
    let keeping: EditSession.RetainedCopy
  }
  @State private var removal: Removal?
  @State private var inspection: RecoverySheet?
  @State private var originals = false
  @State private var query = ""
  @State private var loading = false

  private func refresh() async {
    loading = true
    defer { loading = false }
    do { items = try await session.recoveryCopies() } catch is CancellationError { return } catch {
      model.alert = error.localizedDescription
    }
  }
  private func export(_ item: EditSession.RecoveryCopy) {
    guard let origin = try? CopyOrigin(model, id: id), origin.bridge.edits === session else {
      return
    }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = item.path.remoteName ?? "Copy"
    model.runRecovery(id) {
      try await origin.export(panel, in: model, edits: session, phase: L("Salvando cópia…")) {
        dest, folder in
        try await session.exportCopy(item, to: dest, in: folder)
        NSWorkspace.shared.activateFileViewerSelecting([dest])
      }
    }
  }
  private func compare(_ item: EditSession.RecoveryCopy, removing: Bool) {
    guard let origin = try? CopyOrigin(model, id: id), origin.bridge.edits === session else {
      return
    }
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    panel.message =
      removing
      ? L(
        "Selecione uma cópia já salva fora dos dados do disco. O Mountly vai conferir os bytes antes de liberar a remoção."
      ) : L("Selecione o arquivo a comparar. A leitura completa pode baixar conteúdo remoto.")
    model.runRecovery(id) {
      guard let other = try await model.chooseURL(panel, on: origin.mount) else { return }
      try origin.requireAvailable(model)
      guard origin.bridge.edits === session else { return }
      let phase = L("Comparando versões…")
      model.working[id] = phase
      defer { if model.unconfirmed[id] == nil { model.working[id] = nil } }
      if removing {
        let folder = try await origin.checkExport(
          model, file: other, edits: session, phase: phase, freeName: false)
        let selected = try await EditSession.RetainedCopy.select(other, in: folder)
        try origin.requireAvailable(model, working: phase)
        removal = Removal(origin: origin, item: item, keeping: selected)
      } else {
        let result = try await session.compareCopy(item, with: other)
        try origin.requireAvailable(model, working: phase)
        inspection = RecoverySheet(source: item.path, chosen: other.path, result: result)
      }
    }
  }

  private var choices: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        icon("chevron.backward", L("Voltar"), back)
        Text(L("Cópias de recuperação")).font(.headline)
        Spacer()
        icon("folder", L("Mostrar no Finder")) { NSWorkspace.shared.open(session.recoveryFolder) }
          .disabled(items.isEmpty)
      }
      Button(L("Originais do disco")) { originals = true }
      Text(
        L(
          "Para remover um backup, indique uma cópia independente já salva no Mac. O Mountly confere o conteúdo antes da remoção."
        )
      )
      .font(.callout).fixedSize(horizontal: false, vertical: true)
      if loading && items.isEmpty {
        ProgressView().controlSize(.small)
      } else if items.isEmpty {
        Text(L("Nenhuma cópia de recuperação.")).foregroundStyle(.secondary)
      } else {
        HStack {
          TextField(L("Filtrar por nome"), text: $query).textFieldStyle(.roundedBorder)
          Text(
            ByteCountFormatter.string(
              fromByteCount: items.reduce(Int64(0)) { $0 + $1.bytes }, countStyle: .file)
          ).font(.caption)
        }
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(
              items.filter { query.isEmpty || $0.path.localizedCaseInsensitiveContains(query) }
            ) { item in
              VStack(alignment: .leading, spacing: 4) {
                Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
                Text(
                  (item.local ? "Mac" : L("Servidor")) + " · "
                    + item.time.formatted(date: .numeric, time: .shortened) + " · "
                    + ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
                ).font(.caption).foregroundStyle(.secondary)
                HStack {
                  Button(L("Salvar cópia…")) { export(item) }.controlSize(.small)
                  Button(L("Comparar…")) { compare(item, removing: false) }.controlSize(.small)
                  Spacer()
                  icon("trash", L("Mover para o Lixo")) { compare(item, removing: true) }
                }
              }
              Divider()
            }
          }
        }.frame(height: 240)
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      choices.disabled(
        model.working[id] != nil || model.copies[id] != nil || model.recoveryJobs[id] != nil)
      HStack {
        if let message = model.working[id] { Text(message).font(.caption) }
        CancelRecovery(model: model, id: id)
      }
    }
    .sheet(isPresented: $originals) {
      OriginalRecoveryView(model: model, session: session, id: id)
    }
    .task { await refresh() }
    .sheet(item: $inspection) { $0 }
    .confirmationDialog(
      L("Mover esta cópia de recuperação para o Lixo?"),
      isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
      titleVisibility: .visible, presenting: removal
    ) { choice in
      Button(L("Mover para o Lixo"), role: .destructive) {
        model.runRecovery(id) {
          try choice.origin.requireAvailable(model)
          guard choice.origin.bridge.edits === session else { return }
          model.working[id] = L("Comparando versões…")
          defer { if model.unconfirmed[id] == nil { model.working[id] = nil } }
          try await session.trashCopy(choice.item, keeping: choice.keeping)
          await refresh()
        }
      }
      Button(L("Cancelar"), role: .cancel) {}
    } message: { choice in
      Text(choice.item.path + "\n" + L("Manter") + " · " + choice.keeping.url.path)
    }
  }
}

struct RecoverySheet: View, Identifiable {
  let id = UUID()
  let source: String
  let chosen: String
  let result: EditSession.RecoveryComparison
  @Environment(\.dismiss) private var dismiss

  private func column(_ name: String, _ file: EditSession.InspectedFile) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(verbatim: name).lineLimit(2).truncationMode(.middle).help(name)
      Text(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
      Text("SHA-256").font(.caption)
      Text(verbatim: String(file.checksum.prefix(32)) + "\n" + String(file.checksum.suffix(32)))
        .font(.system(.caption, design: .monospaced)).textSelection(
          .enabled)
      Divider()
      ScrollView {
        if let text = file.text {
          Text(verbatim: text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
          Text(L("Prévia disponível apenas para texto UTF-8 de até 32 KiB.")).foregroundStyle(
            .secondary)
        }
      }
    }.frame(maxWidth: .infinity, alignment: .topLeading)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(
        result.identical ? L("Mesmo conteúdo") : L("Conteúdos diferentes"),
        systemImage: result.identical ? "equal.circle" : "notequal"
      )
      .font(.headline)
      Text(
        result.sameAttributes ? L("Atributos do Mac idênticos") : L("Atributos do Mac diferentes")
      )
      .font(.callout)
      HStack(alignment: .top, spacing: 14) {
        column(L("Backup") + " · " + source, result.backup)
        Divider()
        column(chosen, result.other)
      }
      HStack {
        Spacer()
        Button(L("Fechar")) { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }.padding(20).frame(width: 660, height: 430)
  }
}
