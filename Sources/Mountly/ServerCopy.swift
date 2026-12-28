import AppKit
import MountCore

extension Manager {
  func copyOnServer(_ id: UUID, path: String, entry: Entry) {
    guard let bridge = bridges[id], bridge.storage.profile.kind == .s3,
      bridge.storage.profile.canWrite, !bridge.isLocal, !entry.directory, entry.versioned,
      entry.size >= 0, entry.size <= Int64.max / 2, working[id] == nil, copies[id] == nil
    else { return }
    let readback = ByteCountFormatter.string(fromByteCount: entry.size * 2, countStyle: .file)
    let alert = NSAlert()
    alert.messageText = L("Copiar no S3…")
    alert.informativeText =
      L(
        "Informe um caminho novo dentro desta conexão, incluindo o nome do arquivo. A verificação lê a origem e a cópia pelo Mac."
      ) + "\n\n" + L("Origem") + " · /" + path + "\n" + L("Dados para baixar") + " · " + readback
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    field.placeholderString = L("pasta/arquivo.ext")
    field.setAccessibilityLabel(L("Caminho de destino"))
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.addButton(withTitle: L("Copiar no S3"))
    alert.addButton(withTitle: L("Cancelar"))
    guard alert.runModal() == .alertFirstButtonReturn, bridges[id] === bridge,
      working[id] == nil, copies[id] == nil
    else { return }
    let dest = field.stringValue
    guard !dest.isEmpty, dest != path, let parts = try? pathParts(dest),
      parts.joined(separator: "/") == dest
    else {
      self.alert = L("Caminho inválido.")
      return
    }
    working[id] = L("Copiando e verificando no S3…")
    let session = bridge.storage.sessionGeneration
    Task {
      defer { working[id] = nil }
      do {
        try await bridge.storage.apply(.copyS3(dest, entry), to: path, session: session)
        remember(L("Cópia confirmada") + " · " + dest + " · " + readback)
        self.alert = L("Cópia confirmada") + " · " + dest
      } catch {
        self.alert =
          error.localizedDescription + " " + L("Confira o destino antes de repetir a cópia.")
      }
    }
  }
}

extension Manager {
  func recycleOnServer(
    _ id: UUID, path: String, entry: Entry, refresh: @escaping @MainActor () -> Void
  ) {
    guard let bridge = bridges[id], bridge.storage.profile.kind == .s3,
      bridge.storage.profile.canWrite, !bridge.isLocal, !entry.directory, entry.versioned,
      entry.size >= 0, entry.size <= Int64.max / 2, working[id] == nil, copies[id] == nil,
      transfers[id] == nil
    else { return }
    let original = S3Trash.original(path)
    guard let destination = original ?? S3Trash.destination(path) else {
      alert = S3Trash.unavailable.localizedDescription
      return
    }
    let session = bridge.storage.sessionGeneration
    let restoring = original != nil
    working[id] = L("Verificando versão…")
    Task {
      defer { working[id] = nil }
      var attempted = false
      do {
        let info = try await bridge.storage.objectInfo(path, entry: entry)
        guard info.version != nil, !info.protected, info.state == .online else {
          throw S3Trash.unavailable
        }
        let dialog = NSAlert()
        dialog.alertStyle = .warning
        dialog.messageText =
          restoring ? L("Restaurar cópia no S3?") : L("Mover para a lixeira do S3?")
        let message =
          restoring
          ? L(
            "Cria uma cópia no caminho indicado se o nome estiver livre. A cópia da lixeira permanece no servidor."
          )
          : L(
            "A cópia ficará visível na mesma pasta e poderá gerar custos. Após conferir a cópia, o Mountly removerá o nome original. As regras de retenção do servidor continuam valendo."
          )
        dialog.informativeText =
          message + "\n\n" + L("Origem") + " · /" + path + "\n"
          + L("Destino") + " · /" + destination + "\n" + L("Dados para baixar") + " · "
          + ByteCountFormatter.string(fromByteCount: entry.size * 2, countStyle: .file)
        dialog.addButton(withTitle: L("Cancelar"))
        dialog.addButton(
          withTitle: restoring ? L("Restaurar cópia") : L("Mover para a lixeira do S3"))
        guard dialog.runModal() == .alertSecondButtonReturn,
          bridges[id] === bridge, copies[id] == nil, transfers[id] == nil
        else { return }
        working[id] = L("Copiando e verificando no S3…")
        let action: Storage.Change =
          restoring ? .copyS3(destination, entry) : .recycleS3(destination, info)
        attempted = true
        try await bridge.storage.apply(action, to: path, session: session)
        remember(dialog.messageText.replacingOccurrences(of: "?", with: "") + " · " + destination)
        self.alert = L("Cópia confirmada") + " · " + destination
      } catch {
        self.alert = error.localizedDescription
        if attempted {
          self.alert =
            error.localizedDescription + "\n"
            + L("Confira os dois caminhos antes de repetir a operação.") + "\n/" + path + "\n/"
            + destination
        }
      }
      if attempted, bridges[id] === bridge {
        bridge.storage.refresh()
        refresh()
      }
    }
  }
}
