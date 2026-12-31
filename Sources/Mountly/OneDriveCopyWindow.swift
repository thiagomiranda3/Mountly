import AppKit
import MountCore
import SwiftUI

@MainActor final class OneDriveCopyWindow: CloudCopyWindow {
  enum Step {
    case selection
    case review(OneDriveCopyPermit, String)
    case result(OneDriveCopyPermit.Outcome)
    case comparison(OneDriveCopyPermit.Comparison)
    case checkedAttempt(OneDriveCopyPermit.Comparison)
  }
  @Published private(set) var step = Step.selection
  @Published var clientID = "" {
    didSet { if oldValue != clientID, history?.result != nil { history?.result = nil } }
  }
  override var canBrowseHistory: Bool {
    if case .selection = step { return selection == nil }
    return false
  }
  override var canCheckRecord: Bool {
    history?.record != nil && OneDriveCopyLogin.accepts(clientID)
  }
  @Published var rememberID = false {
    didSet {
      if oldValue && !rememberID {
        Manager.defaults.removeObject(forKey: Self.preference(connection.id))
      }
    }
  }

  static func preference(_ id: UUID) -> String { "oneDriveApplication-" + id.uuidString }
  var canAuthorize: Bool {
    selection != nil && OneDriveCopyLogin.accepts(clientID) && OneDriveCopyPermit.validName(name)
  }

  #if DEBUG
    var testGrant: (@MainActor (OneDriveCopyLogin, Account) async throws -> OneDriveCopyPermit)?
  #endif

  init(
    _ model: Manager, connection: Summary, account: @escaping @MainActor () async throws -> Account
  ) {
    super.init(
      model, connection: connection, size: NSSize(width: 510, height: 470), account: account)
    if let previous = Manager.defaults.string(forKey: Self.preference(connection.id)),
      OneDriveCopyLogin.accepts(previous)
    {
      clientID = previous
      rememberID = true
    }
    install(OneDriveCopyView(flow: self), title: L("Cópia no OneDrive"))
  }

  override var showsOutcome: Bool {
    switch step {
    case .result, .comparison, .checkedAttempt: true
    default: false
    }
  }

  override func discardSetup() { clientID = "" }

  override func discardConsent() -> Bool {
    guard case .review = step else { return false }
    step = .selection
    return true
  }

  override func clear() {
    step = .selection
    super.clear()
  }

  override func recover(from error: Error) {
    if case .result(.uncertain) = step {
      if !(error is CancellationError) { issue = error.localizedDescription }
    } else if error is CancellationError {
      step = .selection
    } else if (error as? Failure)?.status == 409 {
      step = .selection
      issue = error.localizedDescription
    } else {
      super.recover(from: error)
    }
  }

  func goBack() {
    guard !working, !closed else { return }
    if case .review = step { step = .selection } else { clear() }
  }

  func choose() {
    guard case .selection = step, history == nil else { return }
    run(L("Aguardando escolha…"), local: true) { _ in
      guard
        let url = await self.chooseFile(
          L("Escolha um arquivo de 1 byte a 1 GiB para enviar ao OneDrive."))
      else { return }
      try await self.prepare(url)
    }
  }

  #if DEBUG
    func preview(_ url: URL) {
      guard case .selection = step, history == nil else { return }
      run(L("Conferindo seleção…"), local: true) { _ in try await self.prepare(url) }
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

  private func compare(_ check: OneDriveCopyPermit.Check, job id: UUID) async throws
    -> OneDriveCopyPermit.Comparison
  {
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
    return try await permit.checkAttempt(for: verified, progress: self.progress(for: id))
  }

  override func compareRecord(_ record: CloudCopyRecord, job: UUID) async throws
    -> CloudCopyHistory.Result
  {
    let application = clientID
    let attempt = try await record.oneDriveCheck(for: account(), clientID: application)
    try Task.checkCancellation()
    guard !closed, history?.record?.id == record.id, clientID == application else {
      throw ProfileList.mismatch
    }
    switch try await compare(attempt, job: job) {
    case .matches: return .matches
    case .different: return .different
    case .changed: return .changed
    case .absent: return .missing
    }
  }

  func checkAttempt() {
    guard case .result(.uncertain(let check)) = step, selection == nil else { return }
    run(L("Conferindo a conta…")) { [self] id in
      let result = try await compare(check, job: id)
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
        let result = try await permit.send(
          selection, as: target, for: current, recordingAt: self.recordingBase, progress: update)
        self.step = .result(result)
      }
      self.selection = nil
    }
  }
}
