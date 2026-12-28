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
