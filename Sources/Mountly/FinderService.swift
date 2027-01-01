import AppKit
import MountCore

/// One Services entry. Its actions are chosen only after resolving a
/// local selection through the bridge which currently owns that mount point.
struct FinderSelection: Sendable {
  enum Action: Sendable, Equatable {
    case save, prepare, inspect, link
    var title: String {
      switch self {
      case .save: L("Salvar cópia offline…")
      case .prepare: L("Preparar para uso offline…")
      case .inspect: L("Consultar versão no servidor")
      case .link: L("Copiar link S3 por 15 minutos…")
      }
    }
  }

  let id: UUID
  let bridge: Bridge
  let generation: UInt64
  let path: String
  let directory: Bool
  let indexed: Bool

  var actions: [Action] {
    guard indexed else { return [] }
    var result: [Action] = bridge.edits == nil ? [.save] : [.prepare]
    if !directory && bridge.storage.profile.kind != .demo {
      result.append(.inspect)
      if bridge.edits == nil && bridge.storage.profile.kind == .s3 && Account.supportsLinks {
        result.append(.link)
      }
    }
    return result
  }

  static var invalid: Failure {
    Failure(L("Selecione até 256 itens da mesma pasta em um volume do Mountly."))
  }

  @MainActor static func input(_ pasteboard: NSPasteboard) throws -> [URL] {
    let generation = pasteboard.changeCount
    guard let items = pasteboard.pasteboardItems, (1...256).contains(items.count) else {
      throw invalid
    }
    let urls = try items.map { item in
      guard let value = item.string(forType: .fileURL),
        let file = URL(string: value), file.isFileURL, file.query == nil, file.fragment == nil,
        file.host == nil || file.host == "" || file.host == "localhost"
      else { throw invalid }
      return file
    }
    // A promised representation may resolve while the user copies a
    // different selection. Never review items from two generations.
    guard generation == pasteboard.changeCount else { throw invalid }
    return urls
  }

  struct Batch: Sendable {
    let first: FinderSelection
    let parent: String
    let names: [String: Bool]
    let indexed: Bool
    var actions: [Action] {
      guard indexed else { return [] }
      if names.count == 1 { return first.actions }
      return first.bridge.edits == nil ? [.save] : [.prepare]
    }
    var paths: Set<String> { Set(names.keys.map { parent.appendingRemote($0) }) }
    var summary: String {
      if names.count == 1 { return first.path }
      return L("Seleção do Finder") + " · " + String(names.count) + "\n/" + parent
    }
  }

  @concurrent static func batch(_ urls: [URL], root: URL, bridge: Bridge) async throws -> Batch {
    guard (1...256).contains(urls.count), let initial = urls.first,
      urls.allSatisfy({
        $0.deletingLastPathComponent().pathComponents
          == initial.deletingLastPathComponent().pathComponents
      })
    else { throw invalid }
    let first = try await resolve(initial, root: root, bridge: bridge)
    let parent = first.path.remoteParent
    var names = [String: Bool]()
    var indexed = true
    for (index, url) in urls.enumerated() {
      try Task.checkCancellation()
      let item = index == 0 ? first : try await resolve(url, root: root, bridge: bridge)
      indexed = indexed && item.indexed
      guard item.generation == first.generation, let name = item.path.remoteName,
        parent.appendingRemote(name).utf8.elementsEqual(item.path.utf8),
        names.updateValue(item.directory, forKey: name) == nil
      else { throw invalid }
    }
    return Batch(first: first, parent: parent, names: names, indexed: indexed)
  }

  struct LocalItem: Sendable {
    let relative: String
    let directory: Bool
  }

  #if DEBUG
    @TaskLocal static var inspecting: (@Sendable () throws -> Void)?
  #endif

  /// Neither an open panel nor a Finder service can assume the same disk
  /// still occupies a given path. Inspect the mount on a blocking worker.
  @concurrent static func localItem(_ file: URL, root: URL, allowRoot: Bool = false) async throws -> LocalItem {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try Task.checkCancellation()
      let prefix = root.pathComponents
      let parts = file.pathComponents
      guard root.isFileURL, file.isFileURL, file.query == nil, file.fragment == nil,
        file.host == nil || file.host == "" || file.host == "localhost",
        parts.starts(with: prefix), allowRoot || parts.count > prefix.count
      else { throw invalid }
      let relative = parts.dropFirst(prefix.count).joined(separator: "/")
      guard try pathParts(relative).joined(separator: "/").utf8.elementsEqual(relative.utf8)
      else { throw invalid }

      #if DEBUG
        try inspecting?()
      #endif
      try Task.checkCancellation()
      var mount = stat()
      var info = stat()
      guard lstat(root.path, &mount) == 0, mount.st_mode & S_IFMT == S_IFDIR,
        lstat(root.deletingLastPathComponent().path, &info) == 0, mount.st_dev != info.st_dev
      else { throw invalid }
      info = mount
      var current = root.path
      for part in parts.dropFirst(prefix.count) {
        try Task.checkCancellation()
        current += "/" + part
        guard lstat(current, &info) == 0, info.st_dev == mount.st_dev,
          [S_IFDIR, S_IFREG].contains(info.st_mode & S_IFMT)
        else { throw invalid }
      }
      // A canonically equivalent spelling can identify a different path.
      if !current.utf8.elementsEqual(file.path.utf8) {
        var actual = stat()
        guard lstat(file.path, &actual) == 0, info.st_dev == actual.st_dev,
          info.st_ino == actual.st_ino
        else { throw invalid }
      }
      try Task.checkCancellation()
      return LocalItem(relative: relative, directory: info.st_mode & S_IFMT == S_IFDIR)
    }
  }

  @concurrent static func resolve(_ selection: URL, root: URL, bridge: Bridge) async throws -> Self
  {
    let generation = bridge.storage.sessionGeneration
    let local = try await localItem(selection, root: root)
    guard bridge.storage.sessionGeneration == generation else { throw invalid }
    let path = try await bridge.remotePath(local.relative)
    guard !path.isEmpty else { throw invalid }
    // A new edit or a local rename can have a draft, but it does not
    // necessarily denote a remote item. Offer status only for that batch.
    var indexed = true
    if bridge.edits != nil {
      indexed = (try? await bridge.finderPath(path)) != nil
      try Task.checkCancellation()
    }
    try Task.checkCancellation()
    guard generation == bridge.storage.sessionGeneration else { throw invalid }
    return Self(
      id: bridge.storage.profile.id, bridge: bridge, generation: generation, path: path,
      directory: local.directory, indexed: indexed)
  }
}

extension AppDelegate {
  @objc(mountlySelection:userData:error:)
  func mountlySelection(
    _ pasteboard: NSPasteboard, userData: String?,
    error: AutoreleasingUnsafeMutablePointer<NSString?>?
  ) {
    do {
      let urls = try FinderSelection.input(pasteboard)
      guard let model = Self.manager, let url = urls.first,
        let (id, root) = model.mounts.first(where: {
          url.pathComponents.starts(with: $0.value.pathComponents)
        }), let bridge = model.bridges[id]
      else { throw FinderSelection.invalid }
      let origin = try CopyOrigin(model, id: id)
      Task {
        do {
          try origin.requireMounted(model)
          let selection = try await FinderSelection.batch(urls, root: root, bridge: bridge)
          try origin.requireMounted(model)
          try await model.offerActions(selection)
        } catch {
          NSApp.activate()
          NSAlert(error: error).runModal()
        }
      }
    } catch let failure { error?.pointee = failure.localizedDescription as NSString }
  }
}

extension Manager {
  private func checkSelection(_ item: FinderSelection) throws {
    guard bridges[item.id] === item.bridge, item.generation == item.bridge.storage.sessionGeneration
    else { throw FinderSelection.invalid }
    guard working[item.id] == nil, copies[item.id] == nil, transfers[item.id] == nil else {
      throw Failure(L("Aguarde a operação atual terminar."))
    }
  }

  func offerActions(_ batch: FinderSelection.Batch) async throws {
    let item = batch.first
    let summary = try await finderSummary(batch)
    guard bridges[item.id] === item.bridge, item.generation == item.bridge.storage.sessionGeneration
    else { throw FinderSelection.invalid }
    let profile = item.bridge.storage.profile
    let alert = NSAlert()
    alert.messageText = profile.name
    alert.informativeText = batch.summary + "\n\n" + summary
    let available = batch.indexed && working[item.id] == nil && copies[item.id] == nil && transfers[item.id] == nil
    let offered = available ? batch.actions : []
    for action in offered { alert.addButton(withTitle: action.title) }
    alert.addButton(withTitle: available ? L("Cancelar") : "OK").keyEquivalent = "\u{1b}"
    NSApp.activate()
    let index =
      alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    guard offered.indices.contains(index) else { return }
    try checkSelection(item)
    switch offered[index] {
    case .save:
      if batch.names.count == 1 {
        copyOffline(item.id, source: item.path, folder: item.directory)
      } else {
        copyOffline(item.id, source: batch.parent, folder: true, selection: batch.names)
      }
    case .link:
      presign(Summary(profile), source: item.path)
    case .prepare:
      guard let edits = item.bridge.edits else { throw FinderSelection.invalid }
      let selection = batch.paths
      let plan = try await edits.offlinePlan(selection: selection)
      try checkSelection(item)
      let dialog = NSAlert()
      dialog.messageText = plan.ready ? L("Disponível offline") : L("Preparar para uso offline…")
      dialog.informativeText =
        batch.summary + "\n" + L("Originais") + " · " + String(plan.count) + " · "
        + ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
      if !plan.fits { throw Failure(L("Espaço insuficiente no Mac.")) }
      if plan.ready {
        dialog.runModal()
        return
      }
      dialog.addButton(withTitle: L("Baixar para uso offline"))
      dialog.addButton(withTitle: L("Cancelar"))
      guard dialog.runModal() == .alertFirstButtonReturn else { return }
      try checkSelection(item)
      prepareOffline(edits, id: item.id, selection: selection)
    case .inspect:
      let storage = item.bridge.storage
      storage.refresh()
      let current = try await storage.stat(item.path)
      try checkSelection(item)
      guard !current.directory else { throw FinderSelection.invalid }
      let info = NSAlert()
      info.messageText = L("Versão atual no servidor")
      var lines = [
        item.path, ByteCountFormatter.string(fromByteCount: current.size, countStyle: .file),
      ]
      if current.modified > Date(timeIntervalSince1970: 0) {
        lines.append(current.modified.formatted())
      }
      if current.versioned { lines.append("ETag · " + String(current.etag.prefix(120))) }
      lines.append(L("Somente metadados. O conteúdo local não foi comparado."))
      info.informativeText = lines.joined(separator: "\n")
      info.runModal()
    }
  }
}
