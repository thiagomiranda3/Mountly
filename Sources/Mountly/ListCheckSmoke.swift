#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor func exerciseListCheck(
    _ model: Manager, id: UUID, session: EditSession, point: URL, kind: Provider
  ) async throws {
    guard let bridge = model.bridges[id], bridge.edits === session, model.mountCheck(id) == .off
    else {
      throw Failure("Unexpected mount for list check")
    }
    let before = await bridge.storage.statistics()
    let key = MountCheck.key(id)
    let network = model.simulatedNetwork
    defer {
      model.setMountCheck(id, to: .off)
      model.simulatedNetwork = network
    }
    let paths: Set<String> = ["Planejamento.txt", "Relatório.txt"]
    let item = try await session.saveOfflineSelection(name: "Documentos do projeto", paths: paths)
    let choice = MountCheck.saved(item.reference)

    // A corrupt preference or a missing list must never turn a narrow
    // comparison into a full review.
    Manager.defaults.set(Data([0, 1]), forKey: key)
    model.setMountCheck(id, to: .full)
    guard model.mountCheck(id) == .invalid else {
      throw Failure("Malformed list became a full review")
    }
    model.setMountCheck(id, to: .off)
    model.setMountCheck(id, to: .full)
    model.setMountCheck(id, to: choice)
    guard model.mountCheck(id) == .full else {
      throw Failure("Full preference changed unexpectedly")
    }
    model.setMountCheck(id, to: .off)
    model.setMountCheck(id, to: choice)
    model.setMountCheck(id, to: .full)
    guard model.mountCheck(id) == choice else { throw Failure("List preference widened") }

    model.simulatedNetwork = NetworkConditions(
      wireless: false, ethernet: true, standard: false, ssid: nil)
    model.checkAfterConnecting(id, bridge: bridge)
    await model.listCheckJobs[id]?.value
    guard case .skippedNetwork = model.listChecks[id] else {
      throw Failure("Constrained network ignored")
    }
    model.simulatedNetwork = NetworkConditions(
      wireless: false, ethernet: true, standard: true, ssid: nil)
    model.checkAfterConnecting(id, bridge: bridge)
    let cancelled = model.listCheckJobs[id]
    model.working[id] = "Checking"
    model.working[id] = nil
    await cancelled?.value
    guard cancelled?.isCancelled == true, case .skippedBusy = model.listChecks[id],
      model.listCheckJobs[id] == nil, model.reports[id] == nil,
      await bridge.storage.statistics().requests == before.requests
    else { throw Failure("Foreground work did not displace the automatic check") }

    await model.reconnect(id)
    await model.listCheckJobs[id]?.value
    let after = await bridge.storage.statistics()
    guard model.issues[id] == nil, model.reports[id] == nil,
      model.listCheckJobs[id] == nil, before.bytes == after.bytes, !after.streaming,
      try Data(contentsOf: point.appendingPathComponent("Relatório.txt"))
        == Data("changed locally".utf8)
    else {
      throw Failure(
        "Automatic check changed draft, transferred contents or requested a full review")
    }
    if case .skippedBusy = model.listChecks[id],
      after.memoryPressure || after.powerSaving || ProcessInfo.processInfo.isLowPowerModeEnabled
    {
      try await session.removeOfflineSelection(item)
      print("PASS deferred offline list for memory or power", kind.rawValue)
      return
    }
    guard case .finished(let name, let summary) = model.listChecks[id],
      name == item.name, summary.folders == 1, summary.differences == 2, summary.uncertain == 0,
      summary.matching == 0
    else {
      throw Failure("Missing list summary \(kind) \(String(describing:model.listChecks[id]))")
    }
    if kind == .s3 {
      let plan = try await session.offlinePlan(selection: paths)
      try capture(
        OfflinePane(
          model: model, id: id, session: session, plan: plan, selection: paths, saved: item,
          compare: {}
        ).padding(16).frame(width: 335), "offline-check-saved")
      try capture(
        ListCheckSection(model: model, id: id, session: session, current: nil) { _, _ in }.padding(
          16
        ).frame(width: 335), "offline-check")
    }
    try await session.removeOfflineSelection(item)
    model.checkAfterConnecting(id, bridge: bridge)
    await model.listCheckJobs[id]?.value
    guard case .incomplete = model.listChecks[id], model.reports[id] == nil,
      await bridge.storage.statistics().requests == after.requests
    else {
      throw Failure("Unavailable list made a remote request")
    }
    model.checkAfterConnecting(id, bridge: bridge)
    let stale = model.listCheckJobs[id]
    model.setMountCheck(id, to: .off)
    await stale?.value
    guard stale?.isCancelled == true, model.listChecks[id] == nil, model.listCheckJobs[id] == nil
    else { throw Failure("Disabled check republished stale results") }
    print(
      "PASS automatic list on reconnect", kind.rawValue, "changed", summary.differences, "folders",
      summary.folders, "requests including reconnect", after.requests - before.requests,
      "content bytes", after.bytes - before.bytes)
  }
#endif
