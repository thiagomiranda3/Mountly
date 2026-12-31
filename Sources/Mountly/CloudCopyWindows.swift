import AppKit
import MountCore

extension CloudCopySource.Service {
  @MainActor func makeWindow(
    _ model: Manager, for summary: Summary,
    account: @escaping @MainActor () async throws -> Account
  ) -> CloudCopyWindow {
    switch self {
    case .googleDrive: GoogleDriveCopyWindow(model, connection: summary, account: account)
    case .oneDrive: OneDriveCopyWindow(model, connection: summary, account: account)
    case .dropbox: DropboxCopyWindow(model, connection: summary, account: account)
    }
  }

  var menuTitle: String {
    switch self {
    case .googleDrive: L("Cópia no Google Drive…")
    case .oneDrive: L("Cópia no OneDrive…")
    case .dropbox: L("Enviar cópia à raiz do Dropbox…")
    }
  }
}

extension CloudCopyWindow {
  func present() {
    guard !closed else { return }
    NSApp.activate(ignoringOtherApps: true)
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    window.attachedSheet?.makeKeyAndOrderFront(nil)
  }
}

/// Only open panels are retained. Never use the provider as the key:
/// two volumes of the same kind can belong to different people.
@MainActor final class CloudCopyWindows {
  private struct Entry {
    let mount: UUID
    let panel: CloudCopyWindow
  }
  private var entries: [Entry] = []

  var working: Bool { entries.contains { $0.panel.working } }
  var isEmpty: Bool { entries.isEmpty }

  func working(for id: UUID, mount: UUID?) -> Bool {
    entries.contains { entry in
      entry.panel.connection.id == id && entry.mount == mount
        && entry.panel.working
    }
  }

  func sessionChanged() {
    for entry in entries { entry.panel.sessionChanged() }
  }

  func mountEnded(_ id: UUID, mount: UUID) {
    entries.first { $0.mount == mount && $0.panel.connection.id == id }?.panel.mountEnded()
  }

  func resolve(
    _ connection: Summary, mount: UUID,
    create: () -> CloudCopyWindow
  ) throws -> CloudCopyWindow {
    if let existing = entries.first(where: { $0.panel.connection.id == connection.id }) {
      guard !existing.panel.closed, !existing.panel.detached, existing.mount == mount,
        existing.panel.connection == connection
      else {
        // Do not discard an unknown result or silently retarget a reviewed file.
        throw Failure(L("Feche a janela de cópia da montagem anterior antes de iniciar outra."))
      }
      return existing.panel
    }
    let panel = create()
    guard !panel.closed, panel.connection == connection else {
      panel.window.close()
      throw ProfileList.mismatch
    }
    if let previous = entries.last(where: { !$0.panel.closed && $0.panel.window.isVisible }) {
      let frame = previous.panel.window.frame
      let origin = NSPoint(x: frame.minX + 24, y: frame.maxY - 24)
      panel.window.setFrameTopLeftPoint(origin)
      panel.window.setFrame(
        panel.window.constrainFrameRect(panel.window.frame, to: previous.panel.window.screen),
        display: false)
    }
    entries.append(Entry(mount: mount, panel: panel))
    return panel
  }

  func release(_ panel: CloudCopyWindow) {
    entries.removeAll { $0.panel === panel }
  }

  func frontmost(in ordered: [NSWindow]) -> CloudCopyWindow? {
    for window in ordered {
      if let entry = entries.first(where: {
        !$0.panel.closed && ($0.panel.window === window || $0.panel.window.attachedSheet === window)
      }) {
        return entry.panel
      }
    }
    return entries.last(where: { !$0.panel.closed })?.panel
  }
}

extension Manager {
  func showCloudCopy(_ summary: Summary) {
    let id = summary.id
    guard !updates.staging, working[id] == nil, profiles.contains(summary),
      let instance = mountInstances[id],
      let storage = bridges[id]?.storage, storage.profile.id == id,
      storage.profile.kind == summary.kind,
      let service = storage.cloudCopyService
    else { return }
    let account: @MainActor () async throws -> Account = { [weak self, weak storage] in
      guard let self, let storage, !self.updates.staging,
        self.mountInstances[id] == instance, self.bridges[id]?.storage === storage
      else { throw ProfileList.mismatch }
      let current = try await self.accountForRead(summary)
      guard self.mountInstances[id] == instance, self.bridges[id]?.storage === storage,
        self.working[id] == nil, !self.updates.staging, storage.matchesCloudCopy(current)
      else { throw ProfileList.mismatch }
      return current
    }
    do {
      let panel = try copyWindows.resolve(summary, mount: instance) {
        service.makeWindow(self, for: summary, account: account)
      }
      panel.present()
    } catch {
      alert = error.localizedDescription
    }
  }
}
