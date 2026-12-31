import AppKit
import MountCore
import SwiftUI

/// The menu disappears when the browser opens. Keep one short-lived
/// confirmation window and no persistent write-capable account.
@MainActor
final class DropboxCopyWindow: CloudCopyWindow {
  enum Step {
    case selection
    case browser(DropboxLogin)
    case review(DropboxCopyPermit)
    case result(DropboxCopyPermit.Outcome)
    case comparison(DropboxCopyReview.Result?)
  }
  @Published private(set) var step = Step.selection {
    didSet { window.title = title + " · " + connection.name + " · Mountly" }
  }
  var comparing: Bool {
    if history != nil { return true }
    if case .comparison = step { return true }
    return false
  }
  var title: String { comparing ? L("Conferir cópia no Dropbox") : L("Enviar cópia ao Dropbox") }
  override var name: String {
    didSet { if !issue.isEmpty { issue = "" } }
  }
  override var history: CloudCopyHistory? {
    didSet { window.title = title + " · " + connection.name + " · Mountly" }
  }
  override var canBrowseHistory: Bool {
    if case .selection = step { return selection == nil }
    return false
  }
  override var canCheckRecord: Bool { history?.record != nil }
  override var historyAction: String { L("Apenas conferir") }

  @Published var code = ""
  @Published var sharedConfirmed = false
  @Published private(set) var folderPath = ""
  var fullPath: String { folderPath + "/" + name.precomposedStringWithCanonicalMapping }
  var canSend: Bool {
    guard case .review(let permit) = step else { return false }
    return !working && sharedConfirmed == permit.shared
  }
  private var reference: DropboxCopyReview?
  #if DEBUG
    var previewBrowser: ((URL) -> Bool)?
  #endif

  init(
    _ manager: Manager, connection: Summary,
    account: @escaping @MainActor () async throws -> Account
  ) {
    super.init(
      manager, connection: connection, size: NSSize(width: 510, height: 470), account: account)
    install(DropboxCopyView(flow: self), title: title)
  }

  override var showsOutcome: Bool {
    switch step {
    case .result, .comparison(.some): true
    default: false
    }
  }

  override func discardSetup() { reference = nil }

  override func discardConsent() -> Bool {
    switch step {
    case .browser(let login): login.cancel()
    case .review: break
    default: return false
    }
    code = ""
    sharedConfirmed = false
    step = .selection
    return true
  }

  override func clear() {
    if case .browser(let login) = step { login.cancel() }
    step = .selection
    reference = nil
    code = ""
    folderPath = ""
    sharedConfirmed = false
    super.clear()
  }

  override func recover(from error: Error) {
    if (error as? Failure)?.status == 409 {
      // A conflict consumes this permission. Keep the selection editable.
      step = .selection
      code = ""
      sharedConfirmed = false
      issue = error.localizedDescription
    } else {
      super.recover(from: error)
    }
  }

  func startOver() {
    guard !closed, !working else { return }
    clear()
  }

  func choose() {
    guard case .selection = step, history == nil else { return }
    run(L("Aguardando escolha…"), local: true) { _ in
      guard let url = await self.chooseFile(L("Selecione um arquivo local de até 1 GiB.")) else {
        return
      }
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
    let source = try await CloudCopySource.select(url, for: .dropbox)
    let selected = try await account()
    try Task.checkCancellation()
    guard let address = selected.dropboxCopyAddress, let folder = selected.dropboxCopyFolderPath,
      !closed
    else { throw ProfileList.mismatch }
    folderPath = folder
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
      let login = try await DropboxLogin.prepareCopy(for: selected)
      try Task.checkCancellation()
      guard !self.closed, let folder = selected.dropboxCopyFolderPath,
        folder.utf8.elementsEqual(self.folderPath.utf8)
      else { throw ProfileList.mismatch }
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
      guard permit.address == self.address,
        (permit.folderPath ?? "").utf8.elementsEqual(self.folderPath.utf8)
      else { throw ProfileList.mismatch }
      self.sharedConfirmed = false
      self.step = .review(permit)
    }
  }

  override func compareRecord(_ record: CloudCopyRecord, job: UUID) async throws
    -> CloudCopyHistory.Result
  {
    let reference = try await record.dropboxCheck(for: account())
    try Task.checkCancellation()
    let current = try await account()
    try Task.checkCancellation()
    guard !closed, history?.record?.id == record.id, name.utf8.elementsEqual(reference.name.utf8),
      current.dropboxCopyAddress == address
    else { throw ProfileList.mismatch }
    activity = L("Conferindo o destino em leitura…")
    switch try await reference.compare(for: current, progress: progress(for: job)) {
    case .matches: return .matches
    case .differs: return .different
    case .missing: return .missing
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
    run(L("Conferindo o destino em leitura…")) { [self] id in
      // Retire a previous match before starting a fresh read. A later
      // cancellation or failure must not leave a green result on screen.
      if file == nil { step = .comparison(nil) }
      do {
        let current = try await account()
        guard current.dropboxCopyAddress == address else { throw ProfileList.mismatch }
        let reviewed: DropboxCopyReview
        if let file {
          reviewed = try await DropboxCopyReview.prepare(file, as: target, for: current)
          guard (reviewed.folderPath ?? "").utf8.elementsEqual(folderPath.utf8) else {
            throw ProfileList.mismatch
          }
        } else if let reference {
          reviewed = reference
        } else {
          throw ProfileList.mismatch
        }
        let comparison = try await reviewed.compare(
          for: current, checking: file, progress: progress(for: id))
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
    guard case .review(let permit) = step, let source = selection, canSend else { return }
    let consent = sharedConfirmed
    let destination = name
    run(L("Conferindo a conta…")) { [self] id in
      let current = try await self.account()
      try Task.checkCancellation()
      let reviewed = try permit.review(source, as: destination, for: current)
      let result = try await permit.send(
        source, as: destination, for: current, recordingAt: recordingBase,
        confirmingSharedFolder: consent, progress: progress(for: id))
      self.reference = result == .created ? nil : reviewed
      self.step = .result(result)
      self.selection = nil
    }
  }
}
