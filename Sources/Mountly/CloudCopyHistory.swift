import AppKit
import MountCore

struct CloudCopyHistory {
  enum Result {
    case matches, different, changed, missing, unavailable
  }
  let page: BatchReceipts.HistoryPage
  var record: CloudCopyRecord?
  var result: Result?
}

extension CloudCopyWindow {
  /// Only scan local directory attributes when the empty form is shown.
  /// No credential lookup and no timer while the panel is idle.
  func updatePreviousCount() async {
    guard canBrowseHistory, history == nil, !closed else { return }
    let count = try? await CloudCopyRecord.count(for: connection.id, base: recordingBase)
    guard !Task.isCancelled, !closed, canBrowseHistory, history == nil else { return }
    previousCount = count
  }

  func browseHistory(_ index: Int = 0) {
    guard canBrowseHistory, selection == nil else { return }
    run(L("Lendo registros locais…"), local: true) { [self] _ in
      let items = try await CloudCopyRecord.history(
        for: connection.id, index: index, base: recordingBase)
      try Task.checkCancellation()
      guard !closed, canBrowseHistory else { return }
      previousCount = items.total
      history = CloudCopyHistory(page: items)
      name = ""
      address = ""
    }
  }

  func openRecord(_ row: BatchReceipts.Summary) {
    guard let current = history, current.record == nil, selection == nil, row.recognized,
      current.page.records.contains(where: { $0.id == row.id })
    else { return }
    run(L("Conferindo a conta…"), local: true) { [self] _ in
      let owner = try await account()
      try Task.checkCancellation()
      guard owner.profile.id == connection.id, owner.profile.kind == connection.kind else {
        throw ProfileList.mismatch
      }
      let item = try await CloudCopyRecord.open(row, for: owner, base: recordingBase)
      try Task.checkCancellation()
      guard !closed, let label = owner.cloudAddress else { throw ProfileList.mismatch }
      address = label
      name = item.name
      history = CloudCopyHistory(page: current.page, record: item)
    }
  }

  func checkRecord() {
    guard let record = history?.record, selection == nil, canCheckRecord else { return }
    run(L("Conferindo a conta…")) { [self] id in
      // Retire a prior success before a fresh comparison, even if cancelled.
      history?.result = nil
      let result = try await compareRecord(record, job: id)
      try Task.checkCancellation()
      guard !closed, history?.record?.id == record.id else { throw ProfileList.mismatch }
      history?.result = result
    }
  }

  func closeHistory() {
    guard !working, !closed, let history else { return }
    if history.record != nil {
      browseHistory(history.page.index)
    } else {
      clear()
    }
  }

  private func confirmRemoval(_ item: CloudCopyRecord) async -> Bool {
    #if DEBUG
      if let approveRemoval { return approveRemoval(item) }
    #endif
    let confirmation = NSAlert()
    confirmation.messageText = L("Mover este registro local para o Lixo?")
    confirmation.informativeText =
      item.name + "\n\n"
      + L(
        "O original e a cópia remota serão preservados. Sem o registro, você perde a referência dos bytes desta tentativa."
      )
    let cancel = confirmation.addButton(withTitle: L("Cancelar"))
    cancel.keyEquivalent = "\r"
    confirmation.addButton(withTitle: L("Mover para o Lixo")).hasDestructiveAction = true
    removalSheet = confirmation.window
    defer { removalSheet = nil }
    return await confirmation.beginSheetModal(for: window) == .alertSecondButtonReturn
  }

  func removeRecord() {
    guard let record = history?.record, let page = history?.page, selection == nil else { return }
    run(L("Aguardando confirmação…"), local: true) { [self] _ in
      guard await confirmRemoval(record), !Task.isCancelled, !closed,
        history?.record?.id == record.id
      else { return }
      activity = L("Movendo o registro local…")
      #if DEBUG
        if let moveToTrash {
          try await moveToTrash(record)
        } else {
          guard probeBase == nil else { throw ProfileList.mismatch }
          try await record.trash()
        }
      #else
        try await record.trash()
      #endif
      guard !closed else { return }
      clear()
      let refreshed = try await CloudCopyRecord.history(
        for: connection.id, index: page.index, base: recordingBase)
      try Task.checkCancellation()
      guard !closed else { return }
      previousCount = refreshed.total
      history = CloudCopyHistory(page: refreshed)
    }
  }
}
