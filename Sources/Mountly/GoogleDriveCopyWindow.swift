import AppKit
import MountCore
import SwiftUI

@MainActor final class GoogleDriveCopyWindow: CloudCopyWindow {
  enum Step {
    case selection
    case review(GoogleDriveCopyPermit)
    case result(GoogleDriveCopyPermit.Outcome, String)
    case checked(GoogleDriveCopyPermit.Comparison, String)
  }

  @Published private(set) var step = Step.selection
  @Published private(set) var registration: GoogleDriveRegistration?

  var sameFile: Bool {
    guard let registration, let selection else { return false }
    return !registration.allows(selection)
  }
  var canAuthorize: Bool {
    selection != nil && registration != nil && !sameFile && GoogleDriveCopyPermit.validName(name)
  }

  #if DEBUG
    var testGrant:
      (
        @MainActor (GoogleDriveClient, Account, GoogleDriveCopyPermit.Check?) async throws ->
          GoogleDriveCopyAccess
      )?
  #endif

  init(
    _ model: Manager, connection: Summary, account: @escaping @MainActor () async throws -> Account
  ) {
    super.init(
      model, connection: connection, size: NSSize(width: 520, height: 485), account: account)
    install(GoogleDriveCopyView(flow: self), title: L("Cópia no Google Drive"))
  }

  override func releaseWindow() {
    registration = nil
    if manager?.googleDriveCopyWindow === self { manager?.googleDriveCopyWindow = nil }
  }

  override func clear() {
    step = .selection
    super.clear()
  }

  override func recover(from error: Error) {
    if case .result(.uncertain, _) = step {
      if !(error is CancellationError) { issue = error.localizedDescription }
    } else if error is CancellationError {
      step = .selection
    } else {
      super.recover(from: error)
    }
  }

  func goBack() {
    guard !working, !closed else { return }
    if case .review = step { step = .selection } else { clear() }
  }

  static func suggestion(_ original: String, marker: String = String(UUID().uuidString.prefix(6)))
    -> String
  {
    let base = original.precomposedStringWithCanonicalMapping
    let ext = (base as NSString).pathExtension
    let suffix = " (Mountly " + marker + ")" + (ext.isEmpty ? "" : "." + ext)
    var stem = (base as NSString).deletingPathExtension
    while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
    let result = stem + suffix
    if GoogleDriveCopyPermit.validName(result) { return result }
    return GoogleDriveCopyPermit.validName(base) ? base : ""
  }

  private func canChoose(json: Bool) -> Bool {
    switch step {
    case .selection: return true
    case .result(.uncertain, _): return json
    default: return false
    }
  }

  func choose(json: Bool = false) {
    guard canChoose(json: json) else { return }
    run(L("Aguardando escolha…")) { _ in
      let message =
        json
        ? L("Escolha o JSON de um cliente OAuth para computador do Google.")
        : L("Escolha um arquivo de 1 byte a 1 GiB para enviar ao Google Drive.")
      guard let url = await self.chooseFile(message, json: json) else { return }
      try await self.select(url, json: json)
    }
  }

  #if DEBUG
    func preview(_ url: URL, json: Bool = false) {
      guard canChoose(json: json) else { return }
      run(L("Conferindo seleção…")) { _ in try await self.select(url, json: json) }
    }
  #endif

  private func select(_ url: URL, json: Bool) async throws {
    activity = L("Conferindo seleção…")
    if json {
      // Cancelling the panel keeps the current client. Once a replacement
      // was picked, a failed read must never fall back to the previous one.
      registration = nil
      do {
        let candidate = try await GoogleDriveRegistration(url)
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        registration = candidate
      } catch is CancellationError { throw CancellationError() } catch {
        issue = error.localizedDescription
      }
      return
    }
    clear()
    let file = try await CloudCopySource.select(url, for: .googleDrive)
    let current = try await account()
    try Task.checkCancellation()
    guard !closed, let address = current.googleDriveCopyAddress else { throw ProfileList.mismatch }
    self.address = address
    selection = file
    name = Self.suggestion(file.name)
  }

  private func verified() async throws -> Account {
    let current = try await account()
    try Task.checkCancellation()
    guard !closed, let value = current.googleDriveCopyAddress,
      value.utf8.elementsEqual(address.utf8)
    else { throw ProfileList.mismatch }
    return current
  }

  private func connect(checking attempt: GoogleDriveCopyPermit.Check? = nil) async throws
    -> GoogleDriveCopyAccess
  {
    guard let registration else { throw ProfileList.mismatch }
    let client: GoogleDriveClient
    do {
      client = try await registration.open()
    } catch {
      if !(error is CancellationError) { self.registration = nil }
      throw error
    }
    let current = try await verified()
    activity = L("Aguardando o Google…")
    #if DEBUG
      if let testGrant { return try await testGrant(client, current, attempt) }
    #endif
    return try await GoogleDriveCopyAccess.authorize(client, for: current, checking: attempt) {
      url in
      guard !Task.isCancelled else { return false }
      return NSWorkspace.shared.open(url)
    } current: { [self] in
      activity = L("Conferindo a conta…")
      present()
      return try await verified()
    }
  }

  func authorize() {
    guard case .selection = step, canAuthorize, let selection else { return }
    let target = name
    run(L("Conferindo a conta…")) { [self] _ in
      let access = try await connect()
      activity = L("Reservando o ID da cópia…")
      let permit = try await GoogleDriveCopyPermit.prepare(
        selection, as: target, for: verified(), using: access)
      try Task.checkCancellation()
      guard !closed, target.utf8.elementsEqual(name.utf8), access.application == registration?.id,
        permit.address.utf8.elementsEqual(address.utf8)
      else { throw ProfileList.mismatch }
      step = .review(permit)
    }
  }

  func confirm() {
    guard case .review(let permit) = step, selection != nil else { return }
    run(L("Conferindo a conta…")) { [self] id in
      let current = try await verified()
      guard permit.name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
      else { throw ProfileList.mismatch }
      let result = try await permit.send(for: current, progress: progress(for: id))
      step = .result(result, permit.fileID)
      selection = nil
    }
  }

  func checkAttempt() {
    guard case .result(.uncertain(let attempt), let fileID) = step, selection == nil,
      registration != nil
    else { return }
    run(L("Conferindo a conta…")) { [self] id in
      let access = try await connect(checking: attempt)
      let current = try await verified()
      guard fileID == attempt.fileID, access.application == registration?.id else {
        throw ProfileList.mismatch
      }
      activity = L("Conferindo o conteúdo no Google Drive…")
      let result = try await attempt.compare(
        for: current, using: access, progress: progress(for: id))
      switch result {
      case .changed: issue = L("O arquivo mudou durante a conferência. Confira novamente.")
      case .unavailable:
        issue = L(
          "O ID não está acessível. Pode ter havido uma mudança de permissão. Mantenha o original.")
      case .different, .matches: step = .checked(result, fileID)
      }
    }
  }
}

extension Manager {
  func showGoogleDriveCopy(_ summary: Summary) {
    if let existing = googleDriveCopyWindow {
      existing.present()
      return
    }
    guard !updates.staging, let storage = bridges[summary.id]?.storage,
      storage.offersGoogleDriveCopy
    else { return }
    let flow = GoogleDriveCopyWindow(self, connection: summary) { [weak self, weak storage] in
      guard let self, let storage, !self.updates.staging else { throw ProfileList.mismatch }
      let current = try await self.accountForRead(summary)
      guard self.bridges[summary.id]?.storage === storage,
        self.working[summary.id] == nil, storage.matchesGoogleDriveCopy(current),
        !self.updates.staging
      else { throw ProfileList.mismatch }
      return current
    }
    googleDriveCopyWindow = flow
    flow.present()
  }
}
