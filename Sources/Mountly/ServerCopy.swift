import AppKit
import MountCore

extension Manager {
  func copyOnServer(_ id: UUID, path: String, entry: Entry) {
    guard let bridge = bridges[id], bridge.storage.profile.kind == .s3,
      bridge.storage.profile.canWrite, !bridge.isLocal, !entry.directory, entry.versioned,
      entry.size >= 0, entry.size <= Int64.max / 2, working[id] == nil, copies[id] == nil
    else { return }
    let session = bridge.storage.sessionGeneration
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
    guard let bridge = bridges[id], bridge.storage.profile.kind.web,
      bridge.storage.profile.canWrite, !bridge.isLocal, !entry.directory,
      entry.versioned || (bridge.storage.profile.kind == .dav && S3Trash.original(path) != nil
        && entry.canCheckDAVRetention),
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
        let dav = bridge.storage.profile.kind == .dav
        let action: Storage.Change
        if dav {
          action = .trashDAV(destination, entry, restoring: restoring)
        } else {
          let info = try await bridge.storage.objectInfo(path, entry: entry)
          guard info.version != nil, !info.protected, info.state == .online else {
            throw S3Trash.unavailable
          }
          action = restoring ? .copyS3(destination, entry) : .recycleS3(destination, info)
        }
        let dialog = NSAlert()
        dialog.alertStyle = .warning
        dialog.messageText =
          dav
          ? (restoring ? L("Restaurar cópia no WebDAV?") : L("Mover para a lixeira do WebDAV?"))
          : (restoring ? L("Restaurar cópia no S3?") : L("Mover para a lixeira do S3?"))
        let message =
          restoring
          ? L(
            "Cria uma cópia no caminho indicado se o nome estiver livre. A cópia da lixeira permanece no servidor."
          )
          : dav
            ? L(
              "O arquivo será movido com uma condição de versão. O Mountly compara o conteúdo antes e depois e mantém o novo nome na mesma pasta."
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
          withTitle: restoring
            ? L("Restaurar cópia")
            : dav ? L("Mover para a lixeira do WebDAV") : L("Mover para a lixeira do S3"))
        guard dialog.runModal() == .alertSecondButtonReturn,
          bridges[id] === bridge, copies[id] == nil, transfers[id] == nil
        else { return }
        working[id] = dav ? L("Conferindo lixeira…") : L("Copiando e verificando no S3…")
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

extension Manager {
  func bucketTargets(from id: UUID) -> [Summary] {
    guard let input = bridges[id], input.edits == nil else { return [] }
    return profiles.filter { item in
      guard let target = bridges[item.id], !target.isLocal else { return false }
      return input.storage.profile.canCopyOnService(to: target.storage.profile)
    }
  }

  func copyBetweenBuckets(_ id: UUID, path: String, entry: Entry, to target: Summary) {
    guard let input = bridges[id], let output = bridges[target.id], !output.isLocal,
      !entry.directory, entry.versioned, entry.size >= 0, entry.size <= Int64.max / 2,
      input.storage.profile.canCopyOnService(to: output.storage.profile)
    else { return }
    let from = input.storage.profile
    let to = output.storage.profile
    let first = input.storage.sessionGeneration
    let second = output.storage.sessionGeneration
    func available() -> Bool {
      bridges[id] === input && bridges[target.id] === output
        && first == input.storage.sessionGeneration && second == output.storage.sessionGeneration
        && [id, target.id].allSatisfy {
          working[$0] == nil && copies[$0] == nil && transfers[$0] == nil
        }
    }
    guard available() else { return }
    let choose = NSAlert()
    choose.messageText = L("Copiar entre buckets") + " · " + target.name
    let readback = ByteCountFormatter.string(fromByteCount: 2 * entry.size, countStyle: .file)
    choose.informativeText = [
      L("Origem") + " · "
        + [from.bucket, from.root, path].filter { !$0.isEmpty }.joined(separator: "/"),
      L("Destino") + " · " + to.bucket + "/" + to.root,
      L("Dados para baixar") + " · " + readback,
      L(
        "O serviço copia o objeto. O Mac lê os dois conteúdos para conferir. Use um nome novo e um serviço que respeite gravações condicionais."
      ),
    ].joined(separator: "\n")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
    field.placeholderString = L("pasta/arquivo.ext")
    field.stringValue = entry.name
    field.setAccessibilityLabel(L("Caminho de destino"))
    choose.accessoryView = field
    choose.window.initialFirstResponder = field
    choose.addButton(withTitle: L("Copiar entre buckets"))
    choose.addButton(withTitle: L("Cancelar"))
    guard choose.runModal() == .alertFirstButtonReturn else { return }
    guard available() else {
      alert = L("A sessão mudou. Reinicie a leitura para conferir a versão do arquivo.")
      return
    }
    do {
      let destination = field.stringValue
      let plan = try BucketCopy(
        from: input.storage, path: path, entry: entry, to: output.storage, target: destination)
      for key in [id, target.id] { working[key] = L("Copiando e verificando no S3…") }
      Task {
        defer {
          working[id] = nil
          working[target.id] = nil
        }
        do {
          try await plan.run()
          let note = L("Cópia confirmada") + " · " + to.name + "/" + destination + " · " + readback
          remember(note)
          alert = note
        } catch {
          alert =
            error.localizedDescription + " " + L("Confira o destino antes de repetir a cópia.")
        }
      }
    } catch { alert = error.localizedDescription }
  }
}
