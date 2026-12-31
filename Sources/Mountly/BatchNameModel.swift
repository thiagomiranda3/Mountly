import AppKit
import MountCore
import SwiftUI

extension Manager {
  func showBatchNames(
    id: UUID, bridge: Bridge, directory: String, operation: BatchNameOperation,
    history: Bool = false
  ) {
    do {
      let origin = try MountedOrigin(self, id: id)
      guard origin.bridge === bridge, operation.provider == bridge.storage.profile.kind
      else {
        throw Failure(L("Monte o volume primeiro."))
      }
      let state = BatchNameModel(
        model: self, origin: origin, storage: bridge.storage,
        directory: directory, operation: operation, history: history)
      presentPreview(
        TransferPreviewWindow(
          self, title: state.title, onClose: { state.cancel() },
          content: BatchNameView(state: state)))
    } catch { alert = error.localizedDescription }
  }
}

@MainActor final class BatchNameModel: ObservableObject {
  enum Screen {
    case select
    case preview(BatchNameFolder.Preview)
    case reviewed(BatchNameReview)
    case history(BatchReceipts.HistoryPage)
    case report(BatchNameRecord)
  }
  let manager: Manager
  let origin: MountedOrigin
  let storage: Storage
  let directory: String
  let operation: BatchNameOperation
  private let historyFirst: Bool
  private let base: URL
  private var started = false
  private var job: Task<Void, Never>?
  private var historyIndex = 0

  @Published private(set) var screen = Screen.select
  @Published private(set) var folder: BatchNameFolder?
  @Published private(set) var copyTo: String?
  @Published private(set) var message: String?
  @Published private(set) var issue: String?
  @Published private(set) var activity: String?
  @Published private(set) var stopping = false
  @Published var selection = Set<Int>()
  @Published var rule = BatchNameFolder.Rule()
  var busy: Bool { activity != nil }
  var duplicating: Bool { operation.duplicating }
  var service: String { operation.provider.rawValue }
  var title: String {
    duplicating ? String(format: L("Duplicar em lote no %@"), service) : L("Renomear em lote")
  }
  var canStart: Bool {
    storage.profile.allowsBatch(operation) && origin.bridge?.isLocal == false
  }

  init(
    model: Manager, origin: MountedOrigin, storage: Storage,
    directory: String, operation: BatchNameOperation, history: Bool = false, base: URL? = nil
  ) {
    manager = model
    self.origin = origin
    self.storage = storage
    self.directory = directory
    self.operation = operation
    self.base = base ?? operation.root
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
    copyTo = nil
    screen = .select
    run(L("Lendo a pasta…")) { [self] in
      try origin.requireMounted(manager)
      let result = try await BatchNameFolder.open(storage, path: directory, operation: operation)
      try origin.requireMounted(manager)
      folder = result
    }
  }

  var currentPlan: BatchNameFolder.Preview? {
    switch screen {
    case .preview(let plan): plan
    case .reviewed(let checked): checked.preview
    default: nil
    }
  }

  func continuation() {
    guard !busy, case .report(let record) = screen, record.continued else { return }
    run(L("Abrindo continuação…")) { [self] in
      let linked = try await record.continuation(profile: storage.profile)
      try Task.checkCancellation()
      screen = .report(linked)
    }
  }

  func remaining() {
    guard !busy, canStart, case .report(let record) = screen, record.canContinue else { return }
    run(String(format: L("Conferindo nomes no %@…"), service)) { [self] in
      try origin.requireMounted(manager)
      let plan = try await record.remaining(on: storage)
      try origin.requireMounted(manager)
      try Task.checkCancellation()
      screen = .preview(plan)
    }
  }

  func select() {
    guard !busy else { return }
    clearMessages()
    if let source = currentPlan?.predecessor {
      screen = .report(source)
      return
    }
    screen = .select
    if folder == nil { reload() }
  }

  func sameFolder() {
    guard !busy, case .select = screen else { return }
    clearMessages()
    copyTo = nil
  }

  func chooseDestination() {
    let panel = NSOpenPanel()
    panel.directoryURL = origin.root
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    panel.resolvesAliases = false
    panel.message = L("Escolha uma pasta neste volume.")
    chooseDestination(panel)
  }

  func chooseDestination(_ panel: any MountFilePanel) {
    guard !busy, duplicating, case .select = screen, let folder, canStart,
      let bridge = origin.bridge
    else { return }
    run(L("Escolhendo a pasta de destino…")) { [self] in
      guard let url = try await manager.chooseURL(panel, on: origin) else { return }
      let selected: FinderSelection.LocalItem
      do {
        selected = try await FinderSelection.localItem(url, root: origin.root, allowRoot: true)
      } catch {
        try origin.requireMounted(manager)
        throw Failure(L("Escolha uma pasta neste volume."))
      }
      try origin.requireMounted(manager)
      guard selected.directory else { throw Failure(L("Escolha uma pasta neste volume.")) }
      let path = try await bridge.remotePath(selected.relative)
      try origin.requireMounted(manager)
      let destination = try await folder.selectedDestination(path)
      try origin.requireMounted(manager)
      copyTo = destination
    }
  }

  func preview() {
    guard !busy, case .select = screen, let folder else { return }
    if let copyTo {
      let selected = selection
      let chosen = rule
      run(L("Conferindo as duas pastas…")) { [self] in
        try origin.requireMounted(manager)
        let plan = try await folder.preview(selected, rule: chosen, copyTo: copyTo)
        try origin.requireMounted(manager)
        screen = .preview(plan)
      }
      return
    }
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

  func execute(_ approval: BatchNameReview) {
    guard !busy, case .reviewed(let current) = screen, current === approval,
      approval.preview.operation == operation
    else { return }
    let id = origin.id
    let text =
      duplicating ? String(format: L("Criando cópias no %@…"), service) : L("Renomeando arquivos…")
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
      copyTo = nil
      if let record = approval.preview.predecessor {
        screen = .report(record)
      } else {
        screen = .select
      }
      let result = try await approval.execute(base: base) { [weak self] count in
        await self?.progress(text, count, approval.preview.pairs.count)
      }
      screen = .report(result.record)
      issue = result.interruption
      if !result.record.complete {
        manager.notify(
          storage.profile.name,
          duplicating
            ? L("Cópia interrompida. Confira o histórico do lote.")
            : L("Renomeação interrompida. Confira o histórico do lote."))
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
      copyTo = nil
    }
  }

  func report(_ summary: BatchReceipts.Summary) {
    run(L("Lendo o resultado…")) { [self] in
      let record = try await BatchNameRecord.load(
        summary, profile: storage.profile, base: base, operation: operation)
      try Task.checkCancellation()
      screen = .report(record)
    }
  }

  func observe(_ record: BatchNameRecord) {
    run(L("Conferindo os dois nomes…")) { [self] in
      try origin.requireMounted(manager)
      let result = try await record.observe(on: storage)
      try origin.requireMounted(manager)
      message =
        switch result {
        case .original: L("O conteúdo confere no nome original. Nenhuma nova operação foi enviada.")
        case .renamed: L("O conteúdo confere no nome novo. Nenhuma nova operação foi enviada.")
        case .duplicated:
          L(
            "Os dois arquivos têm o conteúdo conferido. A consulta não identifica quem criou a cópia."
          )
        case .inconclusive:
          duplicating
            ? String(
              format: L("Confira a origem e o destino no %@. Nenhuma operação foi repetida."),
              service)
            : L("Não foi possível confirmar uma única cópia. Confira os dois nomes no servidor.")
        }
    }
  }

  func save(_ record: BatchNameRecord) {
    guard !duplicating, let index = record.uncertain else { return }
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
