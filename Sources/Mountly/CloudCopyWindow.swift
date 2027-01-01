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
  @Published var history: CloudCopyHistory?
  @Published var previousCount: Int?
  #if DEBUG
    var probeBase: URL?
    var approveRemoval: (@MainActor (CloudCopyRecord) -> Bool)?
    var moveToTrash: (@MainActor (CloudCopyRecord) async throws -> Void)?
  #endif
  var recordingBase: URL {
    #if DEBUG
      if let probeBase { return probeBase }
    #endif
    return CloudCopyRecord.root
  }

  var canBrowseHistory: Bool { false }
  var historyAction: String { L("Autorizar e conferir…") }
  var canCheckRecord: Bool { false }
  func compareRecord(_ record: CloudCopyRecord, job: UUID) async throws -> CloudCopyHistory.Result {
    throw ProfileList.mismatch
  }
  @Published var address = ""
  @Published var issue = ""
  @Published var activity = ""
  @Published private(set) var detached = false
  @Published private(set) var stopping = false
  @Published private(set) var fraction: Double?
  @Published var name = ""
  private(set) weak var manager: Manager?
  let account: @MainActor () async throws -> Account
  weak var removalSheet: NSWindow?
  private var job: Task<Void, Never>?
  private enum Session { case local, live, expired }
  private var session = Session.local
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
    window.title = title + " · " + connection.name + " · Mountly"
    let host = NSHostingController(rootView: view)
    host.sizingOptions = .minSize
    window.contentViewController = host
    window.setContentSize(size)
    window.center()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool { !working }

  func windowWillClose(_ notification: Notification) {
    guard !closed else { return }
    closed = true
    job?.cancel()
    clear()
    window.contentViewController = nil
    if !working { releaseWindow() }
  }

  private func releaseWindow() {
    discardSetup()
    manager?.copyWindows.release(self)
  }

  // A completed outcome can survive ejection. A permission or a file
  // selected for this mount must never move to the next one.
  var showsOutcome: Bool { false }

  var previousAttemptsHint: String {
    detached
      ? L(
        "Para conferir um envio sem confirmação, feche esta janela, monte a mesma conexão e abra Tentativas anteriores."
      )
      : L(
        "Você também pode conferir esta cópia em Tentativas anteriores depois de fechar a janela.")
  }

  func discardSetup() {}
  func discardConsent() -> Bool { false }

  private var sessionNotice: String {
    L("A sessão de rede mudou. Confira a conta antes de continuar.")
  }

  func sessionChanged() {
    guard !closed, !detached else { return }
    if working {
      guard session == .live else { return }
      session = .expired
      stop()
    } else if discardConsent() {
      issue = sessionNotice
    }
  }

  private func finishDetaching() {
    if !showsOutcome { clear() }
    selection = nil
    discardSetup()
  }

  func mountEnded() {
    guard !closed, !detached else { return }
    detached = true
    guard working else {
      finishDetaching()
      return
    }
    stop()
    if let picker = window.attachedSheet as? NSSavePanel {
      picker.cancel(nil)
    } else if let sheet = removalSheet, sheet === window.attachedSheet {
      window.endSheet(sheet, returnCode: .cancel)
    }
  }

  func clear() {
    history = nil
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

  func run(
    _ label: String, local: Bool = false,
    _ operation: @escaping @MainActor (UUID) async throws -> Void
  ) {
    guard !working, !closed, !detached, let manager, !manager.updates.staging,
      manager.working[connection.id] == nil
    else { return }
    let id = UUID()
    ticket = id
    session = local ? .local : .live
    activity = label
    issue = ""
    window.standardWindowButton(.closeButton)?.isEnabled = false
    job = Task { @MainActor in
      defer {
        let expired = session == .expired
        session = .local
        ticket = nil
        job = nil
        stopping = false
        fraction = nil
        activity = ""
        if closed {
          clear()
          releaseWindow()
        } else {
          if detached {
            finishDetaching()
          } else if expired {
            _ = discardConsent()
            if !showsOutcome && issue.isEmpty { issue = sessionNotice }
          }
          window.standardWindowButton(.closeButton)?.isEnabled = true
        }
      }
      guard !detached, !closed, session != .expired else { return }
      do {
        try await operation(id)
      } catch {
        if history != nil || session == .expired {
          if !closed, !(error is CancellationError) { issue = error.localizedDescription }
        } else {
          recover(from: error)
        }
      }
    }
  }

  var acceptsDrop: Bool {
    canBrowseHistory && history == nil && selection == nil && !closed && !working && !detached
  }

  // AppKit may still deliver a drop to a view SwiftUI just removed. Check
  // the live state, including the ejection/update guards inside run().
  func dropDocument(_ urls: [URL]) -> Bool {
    guard acceptsDrop, urls.count == 1, let url = urls.first else { return false }
    run(L("Conferindo seleção…"), local: true) { _ in try await self.prepare(url) }
    return working
  }

  func dropAttachment(_ drop: PromiseDrop) -> Bool {
    guard acceptsDrop, drop.count == 1 else { return false }
    run(L("Recebendo anexos…"), local: true) { id in
      let files = try await drop.files()
      guard self.isActive(id), let url = files.urls.first else { throw CancellationError() }
      try await self.prepare(url, promises: files)
    }
    return working
  }

  func prepare(_ url: URL, promises: PromisedSelection? = nil) async throws {
    throw ProfileList.mismatch
  }

  func document(_ url: URL, for service: CloudCopySource.Service, promises: PromisedSelection?)
    async throws -> (
      CloudCopySource, Account
    )
  {
    guard let manager else { throw ProfileList.mismatch }
    clear()
    activity = L("Conferindo seleção…")
    let source = try await CloudCopySource.select(
      url, for: service, excluding: Array(manager.mounts.values), promises: promises)
    try Task.checkCancellation()
    let current = try await account()
    try Task.checkCancellation()
    guard !closed, !detached else { throw CancellationError() }
    try source.requireLocal(excluding: Array(manager.mounts.values))
    return (source, current)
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
    let label: String
    let value: Double?
    switch phase {
    case .queued:
      label = L("Na fila de transferências…")
      value = nil
    case .preparing:
      label = L("Conferindo seleção…")
      value = nil
    case .sending(let done, let size):
      label =
        switch connection.kind {
        case .drive: L("Enviando cópia ao Google Drive…")
        case .dropbox: L("Enviando cópia ao Dropbox…")
        default: L("Enviando cópia ao OneDrive…")
        }
      value = size > 0 ? Double(done) / Double(size) : nil
    case .awaitingReceipt:
      label =
        switch connection.kind {
        case .drive: L("Aguardando a resposta do Google Drive…")
        case .dropbox: L("Aguardando a resposta do Dropbox…")
        default: L("Aguardando a resposta do OneDrive…")
        }
      value = nil
    case .verifying(let done, let size):
      label =
        switch connection.kind {
        case .drive: L("Conferindo o conteúdo no Google Drive…")
        case .dropbox: L("Conferindo o conteúdo no Dropbox…")
        default: L("Conferindo o conteúdo no OneDrive…")
        }
      value = size > 0 ? Double(done) / Double(size) : nil
    case .checkingVersion:
      label =
        switch connection.kind {
        case .drive: L("Conferindo a versão no Google Drive…")
        case .dropbox: L("Conferindo a versão no Dropbox…")
        default: L("Conferindo a versão no OneDrive…")
        }
      value = nil
    }
    if activity != label { activity = label }
    if fraction != value { fraction = value }
  }

  func isActive(_ id: UUID) -> Bool {
    ticket == id && !stopping && !closed && !detached
  }

  func progress(for id: UUID) -> @Sendable (CloudCopyPhase) -> Void {
    { [weak self] phase in
      // The worker emits on one queue. Preserve that order, including
      // the switch from bytes sent to bytes read back.
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isActive(id) else { return }
        self.advance(phase)
      }
    }
  }
}
