import AppKit
import MountCore
import SwiftUI
import UniformTypeIdentifiers

/// Shared lifetime, cancellation and progress for one foreground copy.
/// There is no timer or network activity while a choice is pending.
@MainActor class CloudCopyWindow: NSObject, NSWindowDelegate, ObservableObject {
  let window: NSWindow
  let connection: Summary
  @Published var selection: CloudCopySource?
  @Published var address = ""
  @Published var issue = ""
  @Published var activity = ""
  @Published private(set) var stopping = false
  @Published private(set) var fraction: Double?
  @Published var name = ""
  private(set) weak var manager: Manager?
  let account: @MainActor () async throws -> Account
  private var job: Task<Void, Never>?
  private var ticket: UUID?
  private(set) var closed = false
  var working: Bool { ticket != nil }

  init(
    _ model: Manager, connection: Summary, size: NSSize,
    account: @escaping @MainActor () async throws -> Account
  ) {
    manager = model
    self.connection = connection
    self.account = account
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
    )
    super.init()
    window.delegate = self
    window.isReleasedWhenClosed = false
    window.hidesOnDeactivate = false
  }

  func install<Content: View>(_ view: Content, title: String) {
    let size = window.contentRect(forFrameRect: window.frame).size
    window.title = title + " · Mountly"
    let host = NSHostingController(rootView: view)
    host.sizingOptions = .minSize
    window.contentViewController = host
    window.setContentSize(size)
    window.center()
  }

  func present() {
    guard !closed else { return }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool { !working }

  func windowWillClose(_ notification: Notification) {
    closed = true
    job?.cancel()
    clear()
    window.contentViewController = nil
    if !working { releaseWindow() }
  }

  /// Override to remove only this window from its owning manager.
  func releaseWindow() {}

  func clear() {
    selection = nil
    address = ""
    name = ""
    issue = ""
  }

  func recover(from error: Error) {
    clear()
    if !(error is CancellationError) { issue = error.localizedDescription }
  }

  func stop() {
    guard working, !stopping else { return }
    stopping = true
    fraction = nil
    activity = L("Interrompendo…")
    job?.cancel()
  }

  func run(_ label: String, _ operation: @escaping @MainActor (UUID) async throws -> Void) {
    guard !working, !closed, let manager, !manager.updates.staging else { return }
    let id = UUID()
    ticket = id
    activity = label
    issue = ""
    window.standardWindowButton(.closeButton)?.isEnabled = false
    job = Task { @MainActor in
      defer {
        ticket = nil
        job = nil
        stopping = false
        fraction = nil
        activity = ""
        if closed {
          clear()
          releaseWindow()
        } else {
          window.standardWindowButton(.closeButton)?.isEnabled = true
        }
      }
      do {
        try await operation(id)
      } catch {
        recover(from: error)
      }
    }
  }

  func chooseFile(_ message: String, json: Bool = false) async -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.resolvesAliases = false
    panel.allowsMultipleSelection = false
    if json { panel.allowedContentTypes = [.json] }
    panel.message = message
    guard await panel.beginSheetModal(for: window) == .OK, !Task.isCancelled, !closed else {
      return nil
    }
    return panel.url
  }

  private func advance(_ phase: CloudCopyPhase) {
    let google = connection.kind == .drive
    let label: String
    let value: Double?
    switch phase {
    case .preparing:
      label = L("Conferindo seleção…")
      value = nil
    case .sending(let done, let size):
      label = google ? L("Enviando cópia ao Google Drive…") : L("Enviando cópia ao OneDrive…")
      value = Double(done) / Double(size)
    case .awaitingReceipt:
      label =
        google
        ? L("Aguardando a resposta do Google Drive…") : L("Aguardando a resposta do OneDrive…")
      value = nil
    case .verifying(let done, let size):
      label =
        google
        ? L("Conferindo o conteúdo no Google Drive…") : L("Conferindo o conteúdo no OneDrive…")
      value = Double(done) / Double(size)
    case .checkingVersion:
      label =
        google ? L("Conferindo a versão no Google Drive…") : L("Conferindo a versão no OneDrive…")
      value = nil
    }
    if activity != label { activity = label }
    if fraction != value { fraction = value }
  }

  func progress(for id: UUID) -> @Sendable (CloudCopyPhase) -> Void {
    { [weak self] phase in
      // The worker emits on one queue. Preserve that order, including
      // the switch from bytes sent to bytes read back.
      DispatchQueue.main.async { [weak self] in
        guard let self, self.ticket == id, !self.stopping, !self.closed else { return }
        self.advance(phase)
      }
    }
  }
}
