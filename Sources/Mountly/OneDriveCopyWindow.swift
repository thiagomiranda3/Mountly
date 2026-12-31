import AppKit
import MountCore
import SwiftUI

@MainActor final class OneDriveCopyWindow: NSObject, NSWindowDelegate, ObservableObject {
  enum Step {
    case selection
    case review(OneDriveCopyPermit, String)
    case result(OneDriveCopyPermit.Outcome)
    case comparison(OneDriveCopyPermit.Comparison)
    case checkedAttempt(OneDriveCopyPermit.Comparison)
  }
  let window: NSWindow
  let connection: Summary
  @Published private(set) var step = Step.selection
  @Published private(set) var selection: CloudCopySource?
  @Published private(set) var address = ""
  @Published private(set) var issue = ""
  @Published private(set) var activity = ""
  @Published private(set) var stopping = false
  @Published private(set) var fraction: Double?
  @Published var clientID = ""
  @Published var rememberID = false {
    didSet {
      if oldValue && !rememberID {
        Manager.defaults.removeObject(forKey: Self.preference(connection.id))
      }
    }
  }

  static func preference(_ id: UUID) -> String { "oneDriveApplication-" + id.uuidString }
  @Published var name = ""
  private weak var manager: Manager?
  private let account: @MainActor () async throws -> Account
  private var job: Task<Void, Never>?
  private var ticket: UUID?
  private var closed = false
  var working: Bool { ticket != nil }
  var canAuthorize: Bool {
    selection != nil && OneDriveCopyLogin.accepts(clientID) && OneDriveCopyPermit.validName(name)
  }

  #if DEBUG
    var testGrant: (@MainActor (OneDriveCopyLogin, Account) async throws -> OneDriveCopyPermit)?
  #endif

  init(
    _ model: Manager, connection: Summary, account: @escaping @MainActor () async throws -> Account
  ) {
    manager = model
    self.connection = connection
    self.account = account
    let size = NSSize(width: 510, height: 470)
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
    )
    super.init()
    if let previous = Manager.defaults.string(forKey: Self.preference(connection.id)),
      OneDriveCopyLogin.accepts(previous)
    {
      clientID = previous
      rememberID = true
    }
    window.title = L("Cópia no OneDrive") + " · Mountly"
    window.delegate = self
    window.isReleasedWhenClosed = false
    window.hidesOnDeactivate = false
    let host = NSHostingController(rootView: OneDriveCopyView(flow: self))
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
    clientID = ""
    window.contentViewController = nil
    if !working { release() }
  }

  private func release() {
    if manager?.oneDriveCopyWindow === self { manager?.oneDriveCopyWindow = nil }
  }

  private func clear() {
    step = .selection
    selection = nil
    address = ""
    name = ""
    issue = ""
  }

  func goBack() {
    guard !working, !closed else { return }
    if case .review = step { step = .selection } else { clear() }
  }

  func stop() {
    guard working, !stopping else { return }
    stopping = true
    fraction = nil
    activity = L("Interrompendo…")
    job?.cancel()
  }

  private func run(_ label: String, _ operation: @escaping @MainActor (UUID) async throws -> Void) {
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
          release()
        } else {
          window.standardWindowButton(.closeButton)?.isEnabled = true
        }
      }
      do {
        try await operation(id)
      } catch is CancellationError {
        if case .result(.uncertain) = step { return }
        step = .selection
      } catch {
        if case .result(.uncertain) = step {
          issue = error.localizedDescription
          return
        }
        if let problem = error as? Failure, problem.status == 409 {
          step = .selection
        } else {
          clear()
        }
        issue = error.localizedDescription
      }
    }
  }

  func choose() {
    guard case .selection = step else { return }
    run(L("Aguardando escolha…")) { _ in
      let panel = NSOpenPanel()
      panel.canChooseDirectories = false
      panel.canChooseFiles = true
      panel.resolvesAliases = false
      panel.allowsMultipleSelection = false
      panel.message = L("Escolha um arquivo de 1 byte a 1 GiB para enviar ao OneDrive.")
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
    clear()
    activity = L("Conferindo seleção…")
    let file = try await CloudCopySource.select(url, for: .oneDrive)
    let current = try await account()
    try Task.checkCancellation()
    guard !closed, let address = current.oneDriveCopyAddress else { throw ProfileList.mismatch }
    self.address = address
    selection = file
    name = file.name.precomposedStringWithCanonicalMapping
  }

  func authorize() {
    guard case .selection = step, canAuthorize else { return }
    let target = name
    let application = clientID
    run(L("Conferindo a conta…")) { _ in
      let current = try await self.account()
      try Task.checkCancellation()
      guard self.address == current.oneDriveCopyAddress else { throw ProfileList.mismatch }
      let login = try OneDriveCopyLogin(for: current, clientID: application)
      self.activity = L("Aguardando a Microsoft…")
      let permit = try await self.connect(login, for: current)
      try Task.checkCancellation()
      guard !self.closed, self.address == permit.address, self.name.utf8.elementsEqual(target.utf8),
        application == self.clientID
      else { throw ProfileList.mismatch }
      if self.rememberID {
        Manager.defaults.set(permit.application, forKey: Self.preference(self.connection.id))
      }
      self.step = .review(permit, target)
    }
  }

  private func connect(_ login: OneDriveCopyLogin, for current: Account) async throws
    -> OneDriveCopyPermit
  {
    #if DEBUG
      if let testGrant { return try await testGrant(login, current) }
    #endif
    let reply = try await OneDriveBrowser(window).open(login.authorizationURL)
    try Task.checkCancellation()
    activity = L("Conferindo a conta e a pasta do aplicativo…")
    return try await login.approve(reply, for: account())
  }

  private func advance(_ phase: OneDriveCopyPermit.Phase) {
    let label: String
    let value: Double?
    switch phase {
    case .preparing:
      label = L("Conferindo seleção…")
      value = nil
    case .sending(let done, let size):
      label = L("Enviando cópia ao OneDrive…")
      value = Double(done) / Double(size)
    case .awaitingReceipt:
      label = L("Aguardando a resposta do OneDrive…")
      value = nil
    case .verifying(let done, let size):
      label = L("Conferindo o conteúdo no OneDrive…")
      value = Double(done) / Double(size)
    case .checkingVersion:
      label = L("Conferindo a versão no OneDrive…")
      value = nil
    }
    if activity != label { activity = label }
    if fraction != value { fraction = value }
  }

  private func progress(for id: UUID) -> @Sendable (OneDriveCopyPermit.Phase) -> Void {
    { [weak self] phase in
      // The worker emits on one queue. Preserve that order, including
      // the switch from bytes sent to bytes read back.
      DispatchQueue.main.async { [weak self] in
        guard let self, self.ticket == id, !self.stopping, !self.closed else { return }
        self.advance(phase)
      }
    }
  }

  func checkAttempt() {
    guard case .result(.uncertain(let check)) = step, selection == nil else { return }
    run(L("Conferindo a conta…")) { [self] id in
      let current = try await self.account()
      try Task.checkCancellation()
      guard self.address == current.oneDriveCopyAddress,
        self.name.utf8.elementsEqual(check.name.utf8)
      else { throw ProfileList.mismatch }
      let login = try OneDriveCopyLogin(for: current, clientID: self.clientID, checking: check)
      self.activity = L("Aguardando a Microsoft…")
      let permit = try await self.connect(login, for: current)
      let verified = try await self.account()
      try Task.checkCancellation()
      guard !self.closed, self.name.utf8.elementsEqual(check.name.utf8),
        self.address == permit.address, self.clientID.lowercased() == permit.application
      else { throw ProfileList.mismatch }
      self.activity = L("Conferindo o conteúdo no OneDrive…")
      let result = try await permit.checkAttempt(for: verified, progress: self.progress(for: id))
      if result == .changed {
        self.issue = L("O arquivo mudou durante a conferência. Confira novamente.")
      } else {
        self.step = .checkedAttempt(result)
      }
    }
  }

  func confirm(comparing: Bool) {
    guard case .review(let permit, let target) = step, let selection else { return }
    run(L("Conferindo a conta…")) { [self] id in
      let current = try await self.account()
      try Task.checkCancellation()
      guard !self.closed, self.name.utf8.elementsEqual(target.utf8),
        self.clientID.lowercased() == permit.application
      else { throw ProfileList.mismatch }
      let update = self.progress(for: id)
      if comparing {
        self.activity = L("Conferindo o conteúdo no OneDrive…")
        let result = try await permit.compare(selection, as: target, for: current, progress: update)
        self.step = .comparison(result)
      } else {
        let result = try await permit.send(selection, as: target, for: current, progress: update)
        self.step = .result(result)
      }
      self.selection = nil
    }
  }
}

extension Manager {
  func showOneDriveCopy(_ summary: Summary) {
    if let existing = oneDriveCopyWindow {
      existing.present()
      return
    }
    guard !updates.staging, let storage = bridges[summary.id]?.storage, storage.offersOneDriveCopy
    else { return }
    let flow = OneDriveCopyWindow(self, connection: summary) { [weak self, weak storage] in
      guard let self, let storage, !self.updates.staging else { throw ProfileList.mismatch }
      let current = try await self.accountForRead(summary)
      guard self.bridges[summary.id]?.storage === storage, self.working[summary.id] == nil,
        storage.matchesOneDriveCopy(current),
        !self.updates.staging
      else { throw ProfileList.mismatch }
      return current
    }
    oneDriveCopyWindow = flow
    flow.present()
  }
}
