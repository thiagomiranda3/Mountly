import AppKit
import MountCore

/// A panel belongs to the mount that opened it. Each presentation has
/// one owner, including while the Finder is still loading its contents.
@MainActor protocol MountFilePanel: AnyObject, Sendable {
  func selectedURL() async -> URL?
  func focusPanel()
  func cancelPanel()
}

extension NSSavePanel: MountFilePanel {
  func selectedURL() async -> URL? {
    guard await begin() == .OK else { return nil }
    return url
  }

  func focusPanel() { makeKeyAndOrderFront(nil) }
  func cancelPanel() { cancel(nil) }
}

/// Keep the mount chosen before a panel opens. FSKit mounts may not
/// have an in-process bridge, and a remount can reuse the same URL.
@MainActor struct MountedOrigin {
  let id: UUID
  let root: URL
  let bridge: Bridge?
  let generation: UInt64?
  private let instance: UUID

  init(_ model: Manager, id: UUID) throws {
    guard let point = model.mounts[id], let instance = model.mountInstances[id] else {
      throw Failure(L("Monte o volume primeiro."))
    }
    self.id = id
    root = point
    self.instance = instance
    bridge = model.bridges[id]
    generation = bridge?.storage.sessionGeneration
  }

  func requireMounted(_ model: Manager) throws {
    try Task.checkCancellation()
    guard model.mountInstances[id] == instance, model.mounts[id] == root,
      model.bridges[id] === bridge, bridge?.storage.sessionGeneration == generation
    else {
      throw Failure(L("A sessão mudou. Reinicie a leitura para conferir a versão do arquivo."), 412)
    }
  }

  func selectedPath(_ file: URL, in model: Manager) async throws -> String {
    try requireMounted(model)
    let local: FinderSelection.LocalItem
    do {
      local = try await FinderSelection.localItem(file, root: root)
    } catch is CancellationError { throw CancellationError() } catch {
      try requireMounted(model)
      throw Failure(L("Escolha um arquivo do volume selecionado."))
    }
    try requireMounted(model)
    guard !local.directory else { throw Failure(L("Escolha um arquivo do volume selecionado.")) }
    return local.relative
  }
}

extension Manager {
  /// A modeless panel leaves transfers and other volumes usable. Focus
  /// an existing chooser instead of queuing a second one for this mount.
  func chooseURL(_ panel: any MountFilePanel, on origin: MountedOrigin) async throws -> URL? {
    try origin.requireMounted(self)
    guard let response = try await chooseURL(panel, for: origin.id) else { return nil }
    try origin.requireMounted(self)
    return response
  }

  /// An interrupted upload may also be recovered without a mount.
  func chooseURL(_ panel: any MountFilePanel, for id: UUID) async throws -> URL? {
    try Task.checkCancellation()
    if let current = filePanels[id] {
      current.focusPanel()
      return nil
    }
    filePanels[id] = panel
    defer { if filePanels[id] === panel { filePanels[id] = nil } }
    let response = await withTaskCancellationHandler {
      await panel.selectedURL()
    } onCancel: {
      Task { @MainActor [weak panel] in panel?.cancelPanel() }
    }
    try Task.checkCancellation()
    return response
  }

  func choosePath(_ origin: MountedOrigin) async throws -> String? {
    try origin.requireMounted(self)
    let picker = NSOpenPanel()
    picker.directoryURL = origin.root
    picker.message = L("Escolha um arquivo neste volume.")
    guard let url = try await chooseURL(picker, on: origin) else { return nil }
    return try await origin.selectedPath(url, in: self)
  }
}
