import AppKit
import MountCore
import SwiftUI

extension Manager {
  func showRenames(id: UUID, bridge: Bridge, directory: String, history: Bool = false) {
    do {
      let origin = try MountedOrigin(self, id: id)
      guard origin.bridge === bridge, bridge.storage.profile.kind == .dav else {
        throw Failure(L("Monte o volume primeiro."))
      }
      let state = DAVRenameModel(
        model: self, origin: origin, storage: bridge.storage,
        directory: directory, history: history)
      presentPreview(
        TransferPreviewWindow(
          self, title: L("Renomear em lote"), onClose: { state.cancel() },
          content: DAVRenameView(state: state)))
    } catch { alert = error.localizedDescription }
  }
}

@MainActor final class DAVRenameModel: ObservableObject {
  enum Screen {
    case select
    case preview(DAVRenameFolder.Preview)
    case reviewed(DAVRenameReview)
    case history(BatchReceipts.HistoryPage)
    case report(DAVRenameRecord)
  }
  let manager: Manager
  let origin: MountedOrigin
  let storage: Storage
  let directory: String
  private let historyFirst: Bool
  private let base: URL
  private var started = false
  private var job: Task<Void, Never>?
  private var historyIndex = 0

  @Published private(set) var screen = Screen.select
  @Published private(set) var folder: DAVRenameFolder?
  @Published private(set) var message: String?
  @Published private(set) var issue: String?
  @Published private(set) var activity: String?
  @Published private(set) var stopping = false
  @Published var selection = Set<Int>()
  @Published var rule = DAVRenameFolder.Rule()
  var busy: Bool { activity != nil }
  var canStart: Bool { storage.profile.allowsDAVRenames && origin.bridge?.isLocal == false }

  init(
    model: Manager, origin: MountedOrigin, storage: Storage,
    directory: String, history: Bool = false, base: URL = DAVRenameRecord.root
  ) {
    manager = model
    self.origin = origin
    self.storage = storage
    self.directory = directory
    self.base = base
    historyFirst = history
  }

  func start() {
    guard !started else { return }
    started = true
    if historyFirst || !canStart { history(0) } else { reload() }
  }

  func cancel() {
    guard let job else { return }
    stopping = true
    job.cancel()
  }

  func clearMessages() {
    issue = nil
    message = nil
  }

  private func run(_ title: String, operation: @escaping @MainActor () async throws -> Void) {
    guard job == nil else { return }
    clearMessages()
    activity = title
    job = Task {
      defer {
        activity = nil
        stopping = false
        job = nil
      }
      do {
        try Task.checkCancellation()
        try await operation()
      } catch is CancellationError {
        issue = L("Operação cancelada.")
      } catch {
        issue = error.localizedDescription
      }
    }
  }

  func reload() {
    guard !busy, canStart else { return }
    selection.removeAll()
    folder = nil
    screen = .select
    run(L("Lendo a pasta…")) { [self] in
      try origin.requireMounted(manager)
      let result = try await DAVRenameFolder.open(storage, path: directory)
      try origin.requireMounted(manager)
      folder = result
    }
  }

  func select() {
    guard !busy else { return }
    clearMessages()
    screen = .select
    if folder == nil { reload() }
  }

  func preview() {
    guard !busy, let folder else { return }
    clearMessages()
    do {
      try origin.requireMounted(manager)
      screen = .preview(try folder.preview(selection, rule: rule))
    } catch { issue = error.localizedDescription }
  }

  private func progress(_ label: String, _ current: Int, _ total: Int) {
    activity = "\(label) \(current)/\(total)"
  }

  func review() {
    guard !busy, case .preview(let plan) = screen else { return }
    let text = L("Conferindo arquivos…")
    run(text) { [self] in
      try origin.requireMounted(manager)
      let checked = try await plan.review { [weak self] count in
        await self?.progress(text, count, plan.pairs.count)
      }
      try origin.requireMounted(manager)
      screen = .reviewed(checked)
    }
  }

  func execute(_ approval: DAVRenameReview) {
    guard !busy, case .reviewed(let current) = screen, current === approval else { return }
    let id = origin.id
    let text = L("Renomeando arquivos…")
    run(text) { [self] in
      try origin.requireMounted(manager)
      guard manager.working[id] == nil, manager.copies[id] == nil,
        manager.transfers[id] == nil
      else { throw Failure(L("Aguarde a operação atual.")) }
      manager.working[id] = text
      defer { if manager.working[id] == text { manager.working[id] = nil } }
      // From here a failed or cancelled operation needs a new preview.
      selection.removeAll()
      folder = nil
      screen = .select
      let result = try await approval.execute(base: base) { [weak self] count in
        await self?.progress(text, count, approval.preview.pairs.count)
      }
      screen = .report(result.record)
      issue = result.interruption
      if !result.record.complete {
        manager.notify(
          storage.profile.name, L("Renomeação interrompida. Confira o histórico do lote."))
      }
    }
  }

  func history(_ index: Int? = nil) {
    guard !busy else { return }
    let requested = index ?? historyIndex
    run(L("Abrindo o histórico…")) { [self] in
      let page = try await BatchReceipts.history(origin.id, index: requested, base: base)
      try Task.checkCancellation()
      historyIndex = page.index
      screen = .history(page)
      selection.removeAll()
      folder = nil
    }
  }

  func report(_ summary: BatchReceipts.Summary) {
    run(L("Lendo o resultado…")) { [self] in
      let record = try await DAVRenameRecord.load(summary, profile: storage.profile, base: base)
      try Task.checkCancellation()
      screen = .report(record)
    }
  }

  func observe(_ record: DAVRenameRecord) {
    run(L("Conferindo os dois nomes…")) { [self] in
      try origin.requireMounted(manager)
      let result = try await record.observe(on: storage)
      try origin.requireMounted(manager)
      message =
        switch result {
        case .original: L("O conteúdo confere no nome original. Nenhuma nova operação foi enviada.")
        case .renamed: L("O conteúdo confere no nome novo. Nenhuma nova operação foi enviada.")
        case .inconclusive:
          L("Não foi possível confirmar uma única cópia. Confira os dois nomes no servidor.")
        }
    }
  }

  func save(_ record: DAVRenameRecord) {
    guard let index = record.uncertain else { return }
    run(L("Salvando o original…")) { [self] in
      let panel = NSSavePanel()
      panel.nameFieldStringValue = record.pairs[index].from.name
      panel.message = L("Escolha um nome novo para a cópia.")
      guard let url = try await manager.chooseURL(panel, for: origin.id) else { return }
      let location = try await manager.validateCopyDestination(url, freeName: true)
      try await record.saveOriginal(to: url, in: location)
      message = L("Cópia verificada.") + " " + url.lastPathComponent
    }
  }

  #if DEBUG
    func waitForJob() async { await job?.value }
  #endif
}
