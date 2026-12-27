import MountCore
import SwiftUI

extension Manager {
  func showDisk(_ id: UUID) {
    NSWorkspace.shared.open(EditSession.directory(id))
  }
  func trashDisk(_ id: UUID) {
    guard mounts[id] == nil, working[id] == nil, EditSession.exists(id) else { return }
    let dialog = NSAlert()
    dialog.alertStyle = .warning
    dialog.messageText = L("Mover disco de edição para o Lixo?")
    dialog.informativeText = L(
      "Isso inclui todas as edições locais, inclusive as que você ainda não enviou. Guarde uma cópia antes de continuar. O servidor não será alterado."
    )
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Mover para o Lixo"))
    guard dialog.runModal() == .alertSecondButtonReturn, mounts[id] == nil, working[id] == nil
    else { return }
    do {
      try FileManager.default.trashItem(at: EditSession.directory(id), resultingItemURL: nil)
    } catch { alert = error.localizedDescription }
  }

  func publish(_ session: EditSession, id: UUID, changes: [EditSession.Change]) async -> [String] {
    guard bridges[id]?.edits === session, working[id] == nil, copies[id] == nil, !changes.isEmpty
    else { return [] }
    var sent = [String]()
    defer {
      working[id] = nil
      refreshPending()
    }
    do {
      for (i, change) in changes.enumerated() {
        guard bridges[id]?.edits === session else { break }
        working[id] = L("Enviando ") + "\(i+1)/\(changes.count)"
        try await session.publish(change)
        sent.append(change.path)
        remember(L("Enviado · ") + change.path)
      }
      if sent.count == changes.count { remember(L("Envio verificado no servidor.")) }
    } catch {
      alert = error.localizedDescription
      remember(L("Falha na cópia · ") + changes[sent.count].path)
      notify("Mountly", L("Um envio falhou. Consulte as pendências."))
    }
    return sent
  }
}

struct ReviewEdits: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  @State var changes = [EditSession.Change]()
  @State private var selection = Set<String>()
  @State private var status: String?
  @State private var scanning = false
  @State private var confirm = false
  private var busy: Bool { scanning || model.working[id] != nil || model.copies[id] != nil }
  private func refresh(_ selected: String? = nil) async {
    guard !busy, model.bridges[id]?.edits === session else { return }
    scanning = true
    defer { scanning = false }
    do {
      changes = try await session.review(only: selected)
      selection.removeAll()
      status = changes.isEmpty ? L("Nenhuma alteração detectada.") : nil
    } catch {
      changes = []
      selection.removeAll()
      status = error.localizedDescription
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(L("Disco local · edição"), systemImage: "externaldrive.fill").foregroundStyle(.teal)
      Text(
        L(
          "As edições ficam neste Mac após ejetar. Selecione o que deseja enviar. Renomear cria uma nova cópia no servidor."
        )
      ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button(L("Revisar alterações")) { Task { await refresh() } }
        Spacer()
        Button(L("Escolher arquivo…")) {
          do {
            if let chosen = try model.choosePath(id) {
              Task {
                do {
                  guard let bridge = model.bridges[id], bridge.edits === session else { return }
                  await refresh(try await bridge.remotePath(chosen))
                } catch { model.alert = error.localizedDescription }
              }
            }
          } catch { model.alert = error.localizedDescription }
        }
      }.disabled(busy)
      if !changes.isEmpty {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(changes) { change in
              Toggle(
                isOn: Binding(
                  get: { selection.contains(change.path) },
                  set: { on in
                    if on { selection.insert(change.path) } else { selection.remove(change.path) }
                  })
              ) {
                VStack(alignment: .leading, spacing: 3) {
                  Text(change.path).lineLimit(1).truncationMode(.middle).help(change.path)
                  Text(
                    (change.isNew ? L("Novo") : L("Substituir")) + " · "
                      + ByteCountFormatter.string(fromByteCount: change.bytes, countStyle: .file)
                  ).foregroundStyle(change.isNew ? Color.secondary : Color.orange).font(.caption)
                }
              }
            }
          }
        }.frame(maxHeight: 176).fixedSize(horizontal: false, vertical: true).disabled(busy)
        HStack {
          Text(String(selection.count) + " / " + String(changes.count)).font(.caption)
          Spacer()
          Button(L("Enviar selecionados…")) { confirm = true }.buttonStyle(.borderedProminent)
            .disabled(selection.isEmpty || busy)
        }
      }
      if let working = model.working[id] {
        Text(working)
      } else if scanning {
        ProgressView().controlSize(.small)
      } else if let status {
        Text(status).font(.callout)
      }
      Text(
        L("A revisão compara tamanho e data. Se faltar uma edição, escolha o arquivo manualmente.")
      ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      HStack {
        Button(L("Copiar caminho local")) { model.copyLocation(id) }
        Spacer()
        Button(L("Dados do disco")) { model.showDisk(id) }
      }
    }
    .task { if changes.isEmpty { await refresh() } }
    .confirmationDialog(L("Enviar os arquivos selecionados?"), isPresented: $confirm) {
      Button(L("Enviar")) {
        let publishing = changes.filter { selection.contains($0.path) }
        Task {
          let sent = await model.publish(session, id: id, changes: publishing)
          selection.subtract(sent)
          let done = Set(sent)
          changes.removeAll { done.contains($0.path) }
          status =
            sent.count == publishing.count
            ? L("Envio verificado no servidor.") : L("Envio interrompido. Revise as pendências.")
        }
      }
      Button(L("Cancelar"), role: .cancel) {}
    } message: {
      Text(
        L(
          "Feche os arquivos antes de enviar. Os itens marcados como Substituir serão atualizados no servidor. Exclusões ficam apenas no Mac."
        ))
    }
  }
}
