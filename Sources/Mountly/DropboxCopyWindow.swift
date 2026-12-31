import AppKit
import MountCore
import SwiftUI

/// The menu disappears when the browser opens. Keep one short-lived
/// confirmation window and no persistent write-capable account.
@MainActor final class DropboxCopyWindow: NSObject, NSWindowDelegate, ObservableObject {
  enum Step {
    case selection
    case browser(DropboxLogin)
    case review(DropboxCopyPermit)
    case result(DropboxCopyPermit.Outcome)
    case comparison(DropboxCopyReview.Result?)
  }
  let window: NSWindow
  let connection: Summary
  @Published private(set) var step = Step.selection {
    didSet { window.title = title + " · Mountly" }
  }
  var comparing: Bool {
    if case .comparison = step { return true }
    return false
  }
  var title: String { comparing ? L("Conferir cópia no Dropbox") : L("Enviar cópia ao Dropbox") }
  @Published private(set) var selection: CloudCopySource?
  @Published private(set) var address = ""
  @Published var name = "" { didSet { if !issue.isEmpty { issue = "" } } }
  @Published var code = ""
  @Published private(set) var issue = ""
  @Published private(set) var activity = ""
  @Published private(set) var stopping = false
  private let account: @MainActor () async throws -> Account
  private weak var manager: Manager?
  private var job: Task<Void, Never>?
  private var ticket: UUID?
  private var reference: DropboxCopyReview?
  private var closed = false
  var working: Bool { ticket != nil }
  #if DEBUG
    var previewBrowser: ((URL) -> Bool)?
  #endif

  init(
    _ manager: Manager, connection: Summary,
    account: @escaping @MainActor () async throws -> Account
  ) {
    self.manager = manager
    self.connection = connection
    self.account = account
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 456, height: 408),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
    )
    super.init()
    window.title = title + " · Mountly"
    window.delegate = self
    window.isReleasedWhenClosed = false
    window.hidesOnDeactivate = false
    let host = NSHostingController(rootView: DropboxCopyView(flow: self))
    host.sizingOptions = .minSize
    window.contentViewController = host
    window.setContentSize(NSSize(width: 456, height: 408))
    window.center()
  }

  func present() {
    guard !closed else { return }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool { !working }
  func windowWillClose(_ notification: Notification) {
    guard !closed else { return }
    closed = true
    job?.cancel()
    reset()
    window.contentViewController = nil
    if !working { releaseWindow() }
  }

  private func releaseWindow() {
    if manager?.dropboxCopyWindow === self { manager?.dropboxCopyWindow = nil }
  }

  private func reset() {
    if case .browser(let login) = step { login.cancel() }
    step = .selection
    reference = nil
    selection = nil
    address = ""
    code = ""
    name = ""
    issue = ""
  }

  func startOver() {
    guard !closed, !working else { return }
    reset()
  }

  func stop() {
    guard working else { return }
    stopping = true
    activity = L("Interrompendo…")
    job?.cancel()
  }

  private func run(_ label: String, work: @escaping @MainActor (UUID) async throws -> Void) {
    guard !closed, !working, let manager, !manager.updates.staging else { return }
    let id = UUID()
    ticket = id
    issue = ""
    activity = label
    window.standardWindowButton(.closeButton)?.isEnabled = false
    job = Task { @MainActor in
      defer {
        ticket = nil
        job = nil
        activity = ""
        stopping = false
        if closed {
          reset()
          releaseWindow()
        } else {
          window.standardWindowButton(.closeButton)?.isEnabled = true
        }
      }
      do { try await work(id) } catch is CancellationError { reset() } catch let problem as Failure
        where problem.status == 409
      {
        // A conflict consumes this permission. Keep the local selection
        // available for renaming and require a new explicit approval.
        step = .selection
        code = ""
        issue = problem.localizedDescription
      } catch {
        reset()
        issue = error.localizedDescription
      }
    }
  }

  func choose() {
    run(L("Aguardando escolha…")) { _ in
      let panel = NSOpenPanel()
      panel.canChooseDirectories = false
      panel.canChooseFiles = true
      panel.resolvesAliases = false
      panel.allowsMultipleSelection = false
      panel.message = L("Selecione um arquivo local de até 150 MiB.")
      guard await panel.beginSheetModal(for: self.window) == .OK, let url = panel.url else {
        return
      }
      try await self.prepare(url)
    }
  }

  #if DEBUG
    func preview(_ url: URL) {
      run(L("Conferindo seleção…")) { _ in try await self.prepare(url) }
    }
  #endif

  private func prepare(_ url: URL) async throws {
    reset()
    activity = L("Conferindo seleção…")
    let source = try await CloudCopySource.select(url, for: .dropbox)
    let selected = try await account()
    try Task.checkCancellation()
    guard let address = selected.dropboxCopyAddress, !closed else { throw ProfileList.mismatch }
    self.address = address
    selection = source
    name = source.name.precomposedStringWithCanonicalMapping
  }

  func authorize() {
    guard case .selection = step, selection != nil, DropboxCopyPermit.validName(name) else {
      return
    }
    run(L("Conferindo a conta…")) { _ in
      let selected = try await self.account()
      try Task.checkCancellation()
      guard selected.dropboxCopyAddress == self.address else { throw ProfileList.mismatch }
      let login = try DropboxLogin(copyFor: selected)
      var opened = false
      #if DEBUG
        if let previewBrowser = self.previewBrowser {
          opened = previewBrowser(login.authorizationURL)
        } else {
          opened = NSWorkspace.shared.open(login.authorizationURL)
        }
      #else
        opened = NSWorkspace.shared.open(login.authorizationURL)
      #endif
      guard opened else { throw Failure(L("Não foi possível abrir o navegador.")) }
      self.step = .browser(login)
    }
  }

  func confirmAccount() {
    guard case .browser(let login) = step, !code.isEmpty, !working else { return }
    let input = code
    code = ""
    run(L("Conferindo a conta…")) { _ in
      let selected = try await self.account()
      let permit = try await login.approveCopy(input, for: selected)
      try Task.checkCancellation()
      guard permit.address == self.address else { throw ProfileList.mismatch }
      self.step = .review(permit)
    }
  }

  func compare() {
    let target = name
    let file: CloudCopySource?
    switch step {
    case .selection:
      guard let selection, DropboxCopyPermit.validName(target) else { return }
      file = selection
    case .result(.uncertain), .result(.matchingWithoutReceipt), .comparison:
      guard let reference,
        reference.name.utf8.elementsEqual(target.precomposedStringWithCanonicalMapping.utf8)
      else { return }
      file = nil
    default: return
    }
    run(L("Conferindo o destino em leitura…")) { [self] _ in
      // Retire a previous match before starting a fresh read. A later
      // cancellation or failure must not leave a green result on screen.
      if file == nil { step = .comparison(nil) }
      do {
        let current = try await account()
        guard current.dropboxCopyAddress == address else { throw ProfileList.mismatch }
        let reviewed: DropboxCopyReview
        if let file {
          reviewed = try DropboxCopyReview(file, as: target, for: current)
        } else if let reference {
          reviewed = reference
        } else {
          throw ProfileList.mismatch
        }
        let comparison = try await reviewed.compare(for: current, checking: file)
        try Task.checkCancellation()
        guard !closed, name.utf8.elementsEqual(target.utf8) else { throw ProfileList.mismatch }
        reference = reviewed
        step = .comparison(comparison)
        selection = nil
      } catch is CancellationError {
        // Keep the reference for another manual check.
      } catch {
        if !closed { issue = error.localizedDescription }
      }
    }
  }

  func send() {
    guard case .review(let permit) = step, let source = selection else { return }
    let destination = name
    run(L("Conferindo a conta…")) { [self] id in
      let current = try await self.account()
      try Task.checkCancellation()
      let reviewed = try DropboxCopyReview(source, as: destination, for: current)
      let result = try await permit.send(source, as: destination, for: current) {
        [weak self] phase in
        Task { @MainActor [weak self] in
          guard let self, self.ticket == id, !self.stopping else { return }
          switch phase {
          case .preparing: self.activity = L("Conferindo seleção…")
          case .sending: self.activity = L("Enviando cópia ao Dropbox…")
          case .verifying: self.activity = L("Lendo a versão enviada para conferir os bytes…")
          }
        }
      }
      self.reference = result == .created ? nil : reviewed
      self.step = .result(result)
      self.selection = nil
    }
  }
}

extension Manager {
  func showDropboxCopy(_ summary: Summary) {
    if let existing = dropboxCopyWindow {
      existing.present()
      return
    }
    guard !updates.staging, let storage = bridges[summary.id]?.storage,
      storage.profile.offersDropboxCopy
    else { return }
    let flow = DropboxCopyWindow(self, connection: summary) { [weak self, weak storage] in
      guard let self, let storage, !self.updates.staging else { throw ProfileList.mismatch }
      let selected = try await self.accountForRead(summary)
      guard self.bridges[summary.id]?.storage === storage,
        selected.profile.offersDropboxCopy, self.working[summary.id] == nil,
        !self.updates.staging
      else { throw ProfileList.mismatch }
      return selected
    }
    dropboxCopyWindow = flow
    flow.present()
  }
}
