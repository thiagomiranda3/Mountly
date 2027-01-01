#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor func exerciseWarningRecovery(_ model: Manager, profile p: Profile) async throws {
    let fm = FileManager.default
    let id = p.id
    let pending = Journal.root.appending(path: id.uuidString)
    let folder = URL.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    guard Journal.root.lastPathComponent == "TestPending", !fm.fileExists(atPath: pending.path)
    else { throw Failure("Expected an empty test journal") }
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer {
      try? fm.removeItem(at: folder)
      try? fm.removeItem(at: pending)
    }
    let name = "Contratos/Relatório.pdf"
    let target = folder.appending(path: "Resgate.pdf")
    let peer = Data("peer".utf8)
    let data = Data(repeating: 72, count: 3_145_731)
    func report(_ bytes: Data) throws -> FinderSaveWarnings.Item {
      let copy = try FinderRecovery.fixture(p, path: name, data: bytes)
      model.changed(
        id,
        UploadEvent(
          id: UUID(), path: name,
          stage: .failed(L("Destino modificado.")), localCopyVerified: true, recovery: copy))
      guard let row = model.saveWarnings[id]?.items.first,
        row.recovery?.bytes == Int64(bytes.count)
      else { throw Failure("No file recovery action") }
      return row
    }
    var warning = try report(Data([1]))
    guard let single = warning.recovery, single.receivedSize == "1" + L(" byte recebido") else {
      throw Failure("Single byte label")
    }
    model.alert = nil
    for operation in ["replace", "cancel", "occupied", "copy"] {
      let panel = HeldFilePanel()
      guard let task = model.exportWarning(warning.id, id: id, choosing: panel) else {
        throw Failure("Missing save panel")
      }
      try await panel.waitUntilShown()
      guard model.exportWarning(warning.id, id: id, choosing: HeldFilePanel()) == nil else {
        throw Failure("Repeated save action")
      }
      let old = warning.id
      if operation == "replace" { warning = try report(data) }
      if operation == "occupied" { try peer.write(to: target, options: .withoutOverwriting) }
      panel.finish(operation == "cancel" ? nil : target)
      await task.value
      await model.waitForPending()
      guard model.pendingCount(id) == 2, model.canReviewPending(id),
        model.saveWarnings[id]?.items.first?.id == warning.id
      else { throw Failure("Missing pending edits after \(operation)") }
      switch operation {
      case "replace":
        guard model.alert == FinderRecovery.changed.localizedDescription,
          model.exportWarning(old, id: id, choosing: HeldFilePanel()) == nil,
          !fm.fileExists(atPath: target.path), let chosen = warning.recovery,
          model.warningPanel(chosen).nameFieldStringValue == "Relatório.pdf"
        else { throw Failure("A stale action targeted another save") }
        try capture(
          SaveWarningList(model: model, selected: id).padding(16).frame(width: 368),
          "warning-recovery")
      case "cancel":
        guard model.alert == nil, !fm.fileExists(atPath: target.path) else {
          throw Failure("Unexpected recovery on cancellation")
        }
      case "occupied":
        guard model.alert != nil, try Data(contentsOf: target) == peer else {
          throw Failure("Replaced another local file")
        }
        try fm.removeItem(at: target)
      default:
        guard model.alert == nil, try Data(contentsOf: target) == data else {
          throw Failure("Different or missing recovered edit")
        }
      }
      model.alert = nil
    }
    model.dismissSaveWarning(id, warning: warning.id)
    model.refreshPending(id)
    await model.waitForPending()
    guard model.pendingCount(id) == 2 else { throw Failure("Warning dismissal affected recovery") }
    print("PASS direct save from warning, superseded edit, cancel, occupied name and both journals")
  }
#endif
