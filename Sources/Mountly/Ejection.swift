import AppKit
import MountCore

enum EjectionNotice: Equatable {
  case uploads, history, pending, unavailable

  var title: String {
    switch self {
    case .uploads: L("Há edições aguardando envio.")
    case .history: L("Há versões aguardando cópia local.")
    case .pending: L("Há arquivos locais pendentes.")
    case .unavailable: L("Não foi possível ler a pasta de recuperação.")
    }
  }

  @MainActor func confirm() -> Bool {
    let dialog = NSAlert()
    dialog.messageText = title
    switch self {
    case .uploads, .history:
      dialog.informativeText = L(
        "Se ejetar agora, essas edições ficarão no Mac para revisão manual.")
    case .pending, .unavailable:
      dialog.informativeText = L("Ejetar preserva as cópias pendentes neste Mac.")
    }
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Ejetar"))
    return dialog.runModal() == .alertSecondButtonReturn
  }
}

/// One short-lived decision for one mount. A dialog runs a nested event
/// loop. Neither its answer nor a completed disk read applies to a different
/// session, a new draft, or an operation that started during the wait.
@MainActor struct EjectionCheck {
  let model: Manager
  let id: UUID
  let url: URL
  let bridge: Bridge?
  let observer: AutomaticUploads?
  let phase = L("Conferindo o volume…")
  private let instance: UUID?
  private let session: UInt64?
  private let status: UploadStatus?
  private let events: UUID?
  private let drafts: DraftQueue.Review?
  private let share: ShareCheck?
  private let requested = ContinuousClock.now

  init(_ model: Manager, id: UUID, url: URL) {
    self.model = model
    self.id = id
    self.url = url
    bridge = model.bridges[id]
    observer = model.automatic[id]
    instance = model.mountInstances[id]
    session = bridge?.storage.sessionGeneration
    status = model.automaticStatus[id]
    events = observer?.generation
    drafts = bridge?.edits?.drafts.review
    share = model.shareChecks[id]
  }

  var mounted: Bool {
    model.mountInstances[id] == instance && model.mounts[id] == url
      && model.bridges[id] === bridge && model.shareChecks[id] === share
  }

  func requireIdle() throws {
    guard model.transfers[id] == nil, model.copies[id] == nil,
      model.secondaryCopies[id] == nil, model.serverJobs[id] == nil,
      !model.copyWindows.working(for: id, mount: instance)
    else { throw Failure(L("Conclua a transferência antes de ejetar.")) }
  }

  func revalidate() throws {
    try Task.checkCancellation()
    try requireIdle()
    guard mounted, model.working[id] == phase, bridge?.storage.sessionGeneration == session,
      model.automatic[id] === observer, observer?.generation == events,
      model.automaticStatus[id] == status,
      drafts.map({ bridge?.edits?.drafts.isCurrent($0) == true }) ?? true
    else { throw Failure(L("O volume mudou. Confira as edições e tente ejetar novamente.")) }
  }

  private func pending() async throws -> EjectionNotice? {
    do {
      return try await Journal.inspectPending(id) ? .pending : nil
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      model.refreshPending(id)
      return .unavailable
    }
  }

  func approve(confirm: (@MainActor (EjectionNotice) async throws -> Bool)?) async throws {
    try revalidate()
    var warnings = [EjectionNotice]()
    if case .watching(let count) = status, count > 0 {
      warnings.append(observer?.historyOnly == true ? .history : .uploads)
    }
    if confirm == nil {
      if let warning = warnings.first { throw Failure(warning.title) }
      if let drafts, drafts.needsReview || !drafts.paths.isEmpty {
        throw Failure(EjectionNotice.pending.title)
      }
    }
    let journal = try await pending()
    try revalidate()
    if let journal { warnings.append(journal) }
    var since = requested
    if let confirm {
      for warning in warnings {
        guard try await confirm(warning) else { throw CancellationError() }
        try revalidate()
        since = .now
      }
    } else {
      if let journal { throw Failure(journal.title) }
      if let edits = bridge?.edits, try await edits.hasLocalChanges() {
        throw Failure(EjectionNotice.pending.title)
      }
    }
    try revalidate()
    try await observer?.flushForEjection(since: since)
    try revalidate()
    if !warnings.isEmpty || drafts != nil {
      guard try await pending() == journal else {
        throw Failure(L("O volume mudou. Confira as edições e tente ejetar novamente."))
      }
    }
  }
}
