import AppKit
import MountCore

extension Manager {
  func deliveryTargets(from id: UUID) -> [Summary] {
    guard let source = bridges[id], source.edits == nil,
      (source.storage.profile.kind.usesRename || source.storage.profile.kind == .dav)
    else { return [] }
    return profiles.filter { item in
      guard let output = bridges[item.id] else { return false }
      return output.storage.profile.kind == .s3 && output.storage.profile.canWrite
        && !output.isLocal
    }
  }

  func deliver(_ id: UUID, path: String, folder: Bool, to target: Summary) {
    guard let source = bridges[id], let output = bridges[target.id] else { return }
    func available() -> Bool {
      bridges[id] === source && bridges[target.id] === output
        && [id, target.id].allSatisfy {
          working[$0] == nil && copies[$0] == nil && transfers[$0] == nil
        }
    }
    guard available() else {
      alert = L("Aguarde a operação atual terminar.")
      return
    }
    let choose = NSAlert()
    choose.messageText = L("Copiar para S3") + " · " + target.name
    choose.informativeText = L(
      "Digite um caminho novo no destino, incluindo o nome final. Para retomar, informe o caminho usado antes."
    )
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
    field.setAccessibilityLabel(L("Caminho de destino"))
    field.stringValue = path.remoteName ?? ""
    choose.accessoryView = field
    choose.window.initialFirstResponder = field
    choose.addButton(withTitle: L("Revisar cópia"))
    choose.addButton(withTitle: L("Cancelar"))
    guard choose.runModal() == .alertFirstButtonReturn, available() else { return }
    let dest = field.stringValue
    working[id] = L("Preparando a prévia…")
    working[target.id] = working[id]
    Task {
      defer {
        working[id] = nil
        working[target.id] = nil
      }
      do {
        let plan = try await S3Delivery.review(
          source.storage, path: path, folder: folder, to: output.storage, target: dest)
        guard bridges[id] === source, bridges[target.id] === output else { return }
        let format = { (bytes: Int64) in
          ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        let preview = NSAlert()
        preview.messageText = plan.resuming ? L("Retomar cópia para S3?") : L("Copiar para S3?")
        preview.informativeText = [
          source.storage.profile.name + "/" + path,
          "→ " + target.name + "/" + dest,
          L("Arquivos") + " · " + plan.count.formatted() + " · " + format(plan.bytes),
          L("Maior arquivo temporário") + " · " + format(plan.largest),
          "",
          L(
            "A cópia usa o Mac e verifica o conteúdo, com tráfego adicional. Pode haver custos de rede e armazenamento. Os arquivos já publicados permanecem no S3 se você interromper. Pausar ou cancelar aguarda o envio em curso."
          ),
        ].joined(separator: "\n")
        preview.addButton(withTitle: plan.resuming ? L("Retomar") : L("Copiar para S3"))
        preview.addButton(withTitle: L("Cancelar"))
        guard preview.runModal() == .alertFirstButtonReturn,
          bridges[id] === source, bridges[target.id] === output, copies[id] == nil,
          transfers[id] == nil, transfers[target.id] == nil
        else { return }
        let control = DownloadControl()
        copies[id] = CopyJob(id: id, path: path + " → " + target.name, control: control)
        let updates = copyUpdates(id, control: control)
        defer {
          updates.finish()
          if copies[id]?.control === control { copies[id] = nil }
        }
        working[id] = L("Copiando e verificando no S3…")
        working[target.id] = working[id]
        try await plan.run(control: control, progress: updates.report)
        remember(L("Cópia confirmada") + " · " + target.name + "/" + dest)
        alert = L("Cópia confirmada") + " · " + dest
      } catch is CancellationError {
        remember(L("Cópia cancelada · ") + dest)
      } catch {
        alert = error.localizedDescription + " " + L("Confira o destino antes de repetir a cópia.")
      }
    }
  }
}
