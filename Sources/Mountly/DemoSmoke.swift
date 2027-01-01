#if DEBUG || MOUNTLY_BENCH
  import BadgeKit
  import MountCore
  import SwiftUI

  @MainActor func exerciseDemo(_ model: Manager, ids: inout [UUID]) async throws {
    for _ in 0..<2 {
      var p = Profile()
      p.kind = .demo
      p.name = "Mountly " + String(p.id.uuidString.prefix(5))
      p.localDisk = ids.isEmpty
      ids.append(p.id)
      try model.save(Account(p))
      if p.localDisk == true {
        try await model.mountFromShortcut(Summary(p))
      } else {
        model.mount(Summary(p))
      }
    }
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard model.mounts.count == 2 else {
      throw Failure("Could not mount both demos \(model.issues)")
    }
    try await exerciseReadIndicators(model, ids: ids)
    try await exerciseDemoTransfers(model, ids: ids)
    try await exerciseReopenAndEject(model, ids: ids)
  }

  @MainActor private func exerciseReadIndicators(_ model: Manager, ids: [UUID]) async throws {
    do {
      let selected = try await VolumeQuery().entities(for: [ids[0], UUID()])
      guard selected.map(\.id) == [ids[0]],
        await model.shortcutStatus(ids[0]) == L("Montado")
      else { throw Failure("Shortcut profile resolution failed") }
      let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      let copied = try await model.shortcutCopy(ids[0], source: "Leia-me.txt", directory: folder)
      let expected = try Data(contentsOf: copied)
      guard !expected.isEmpty else { throw Failure("Empty shortcut copy") }
      for name in ["Leia-me.txt", "../outside", "/Leia-me.txt"] {
        do {
          _ = try await model.shortcutCopy(ids[0], source: name, directory: folder)
        } catch { continue }
        throw Failure("Shortcut did not refuse path")
      }
      guard try Data(contentsOf: copied) == expected else { throw Failure("Overwritten copy") }
      model.working[ids[0]] = "busy"
      do {
        try await model.shortcutEject(ids[0])
      } catch { model.working[ids[0]] = nil }
      guard model.working[ids[0]] == nil, model.mounts[ids[0]] != nil else {
        throw Failure("Shortcut ignored busy disk")
      }
      print("PASS Shortcuts profile, mount, status, verified copy and busy disk")
      #if DEBUG
        try await exerciseCopyInspection(model, id: ids[1], other: ids[0], root: folder)
        try await exerciseFileSelection(model, id: ids[1], other: ids[0])
      #endif
    }
    do {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      for id in ids {
        guard let root = model.mounts[id], let bridge = model.bridges[id] else {
          throw Failure("No volume")
        }
        let file = root.appendingPathComponent("Leia-me.txt")
        let folder = root.appendingPathComponent("Exemplos")
        let initial = await bridge.storage.statistics()
        let paths = ["Leia-me.txt", "Exemplos/Leia-me.txt"]
        let blank = try await model.finderState(id, bridge: bridge, paths: paths)
        model.copies[id] = CopyJob(
          id: id, path: "display", control: DownloadControl(),
          indicatorPaths: [paths[0]])
        let active = try await model.finderState(id, bridge: bridge, paths: paths)
        model.copies[id]?.paused = true
        let paused = try await model.finderState(id, bridge: bridge, paths: paths)
        model.copies[id] = nil
        guard blank == [.none, .none], active == [.transfer, .none], paused == blank,
          await bridge.storage.statistics().requests == initial.requests
        else {
          throw Failure("Finder state used the wrong path or requested server data")
        }
        print("PASS exact Finder transfer status, pause and no requests", bridge.isLocal)
        for url in [file, folder] {
          board.clearContents()
          guard board.writeObjects([url as NSURL]) else { throw Failure("No test pasteboard") }
          let selection = try FinderSelection.input(board)
          let item = try await FinderSelection.batch(selection, root: root, bridge: bridge).first
          guard item.directory == (url == folder), item.path == url.lastPathComponent,
            item.id == id, item.actions == [.save]
          else { throw Failure("Incorrect Finder selection") }
        }
        board.clearContents()
        guard board.writeObjects([file as NSURL, folder as NSURL]),
          let batch = try? await FinderSelection.batch(
            FinderSelection.input(board), root: root, bridge: bridge),
          batch.names == ["Leia-me.txt": false, "Exemplos": true], batch.actions == [.save],
          batch.paths == ["Leia-me.txt", "Exemplos"], batch.parent.isEmpty,
          (try? await FinderSelection.batch([file, file], root: root, bridge: bridge)) == nil,
          (try? await FinderSelection.batch(
            [file, folder.appendingPathComponent("Montanha.pdf")], root: root, bridge: bridge))
            == nil,
          (try? await FinderSelection.batch(
            Array(repeating: file, count: 257), root: root, bridge: bridge)) == nil,
          (try? await FinderSelection.resolve(root, root: root, bridge: bridge)) == nil,
          (try? await FinderSelection.resolve(URL.temporaryDirectory, root: root, bridge: bridge))
            == nil,
          await bridge.storage.statistics().bytes == initial.bytes
        else { throw Failure("Invalid selection accepted or content downloaded") }
        print(
          "PASS Finder service selection, folder, file, multiple, root, outside and no download",
          bridge.isLocal)
        let contents = try await Task.detached { try Data(contentsOf: file) }.value
        let meter = bridge.storage.readActivity
        var reading = meter.snapshot()
        for _ in 0..<40 where reading == nil {
          try await Task.sleep(for: .milliseconds(25))
          reading = meter.snapshot()
        }
        guard let reading, !contents.isEmpty,
          reading.items.contains(where: {
            $0.path == "Leia-me.txt" && $0.bytes >= Int64(contents.count)
          })
        else { throw Failure("Missing data from the mounted volume") }
        let card = SystemReads(name: bridge.storage.profile.name, meter: meter).card(reading)
        try capture(
          card.frame(width: 324).padding(), bridge.isLocal ? "local-reads" : "network-reads")
        if !bridge.isLocal {
          let jobs = [
            ReadActivity.Preparation(
              path: "Clips/Session.mov", length: 256 << 20, phase: .loading(96 << 20)),
            ReadActivity.Preparation(
              path: "Photos.zip", length: 1 << 30, phase: .verifying(0.67)),
          ]
          let panel = SystemReads(name: "Studio", meter: meter)
          try capture(panel.preparing(jobs).frame(width: 324).padding(), "network-preparing")
        }
        let warning = ReadActivity.Interruption(
          date: Date(), filename: "Relatório da equipe.txt", cause: .changed)
        let notice = SystemReads(
          name: bridge.storage.profile.name, meter: meter, readOnlyDisk: bridge.isLocal
        ).interrupted(warning)
        try capture(
          notice.frame(width: 304).padding(), bridge.isLocal ? "local-failure" : "network-failure")
        if !bridge.isLocal {
          let attentionBefore = model.menuNeedsAttention
          guard model.readIssues[id] == nil else { throw Failure("Unexpected read warning") }
          meter.failAttributeReadForTesting(paths[0])
          for _ in 0..<60 where model.readIssues[id] == nil {
            try await Task.sleep(for: .milliseconds(15))
          }
          guard let issue = model.readIssues[id]?.first, issue.filename == paths[0],
            issue.attributes,
            model.menuNeedsAttention, issue.id == meter.interruption?.id,
            try await model.finderState(id, bridge: bridge, paths: paths) == [.failure, .none]
          else { throw Failure("Missing Finder or menu attribute warning") }
          try capture(Panel(model: model), "network-attribute-menu")
          try capture(
            Panel(model: model).transfers.frame(width: 368),
            "network-attribute-transfers")
          try capture(
            SystemReads(name: bridge.storage.profile.name, meter: meter).interrupted(issue)
              .frame(width: 304).padding(),
            "network-attribute-warning")
          guard let other = model.bridges[ids[0]]?.storage.readActivity else {
            throw Failure("Missing second disk")
          }
          other.failAttributeReadForTesting(paths[1])
          for _ in 0..<60 where model.readIssues[ids[0]] == nil {
            try await Task.sleep(for: .milliseconds(15))
          }
          let panel = Panel(model: model)
          guard let second = model.readIssues[ids[0]]?.first,
            panel.warningProfiles(startingWith: id).map(\.id) == [id, ids[0]],
            panel.warningProfiles(startingWith: ids[0]).map(\.id) == [ids[0], id]
          else { throw Failure("The selected volume should appear first") }
          meter.dismiss(issue.id)
          for _ in 0..<60 where model.readIssues[id] != nil {
            try await Task.sleep(for: .milliseconds(15))
          }
          guard model.menuNeedsAttention, model.readIssues[ids[0]]?.first?.id == second.id else {
            throw Failure("Dismissing one warning also dismissed another")
          }
          other.dismiss(second.id)
          for _ in 0..<60 where model.readIssues[ids[0]] != nil {
            try await Task.sleep(for: .milliseconds(15))
          }
          guard model.readIssues.isEmpty, model.menuNeedsAttention == attentionBefore,
            try await model.finderState(id, bridge: bridge, paths: paths) == blank
          else { throw Failure("Stale Finder or menu attribute warning") }
          print("PASS menu and Finder attribute warning, exact path and dismissal")
        }
        print("PASS mounted read activity", bridge.isLocal, contents.count, reading.total.bytes)
      }
    }
  }

  @MainActor private func exerciseDemoTransfers(_ model: Manager, ids: [UUID]) async throws {
    model.pin(ids[1], path: "Exemplos", enabled: true)
    guard model.favorites(ids[1]) == ["Exemplos"], model.favorites(ids[0]).isEmpty
    else { throw Failure("Favorites leaked between profiles") }
    try capture(Panel(model: model), "panel")
    try capture(Panel(model: model).transfers, "transfers")
    var sample = CopyJob(id: ids[0], path: "Backup.zip", control: DownloadControl())
    sample.done = 5 << 20
    sample.total = 32 << 20
    sample.rate.observe(0, at: .now - .seconds(1))
    sample.rate.observe(sample.done)
    model.copies[ids[0]] = sample
    try capture(Panel(model: model).transfers.frame(width: 368), "transfer-progress")
    model.copies[ids[0]] = nil
    let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tempCopy) }
    guard let source = model.bridges[ids[0]]?.storage else { throw Failure("Missing source") }
    let stats = await source.statistics()
    try capture(
      VolumeHealthView(storage: source, pending: 1, showPending: {}).padding(16).frame(
        width: 368),
      "health")
    try capture(
      S3EstimateView(storage: source, close: {}).padding(16).frame(width: 368), "pricing")
    guard await source.statistics().requests == stats.requests else {
      throw Failure("Diagnostics opened a connection")
    }
    try capture(
      VolumeDetails(
        model: model, summary: model.profiles[0], back: {}, initialActivity: .complete(stats)),
      "volume"
    )
    try capture(
      VolumeDetails(
        model: model, summary: model.profiles[0], back: {},
        initialActivity: .busy(source.transportHealth)), "volume-busy"
    )
    model.invalidateSessions()
    let cold = await source.statistics()
    guard !cold.connected, cold.entries == 0 else { throw Failure("Session reset") }
    await model.reconnect(ids[0])
    let warm = await source.statistics()
    guard warm.entries > 0, model.issues[ids[0]] == nil else { throw Failure("Reconnect") }
    try await model.startCopy(CopyOrigin(model, id: ids[0]), path: "Leia-me.txt", dest: tempCopy)
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(50)) }
    guard FileManager.default.fileExists(atPath: tempCopy.path), !model.history.isEmpty else {
      throw Failure("Offline copy failed")
    }
    try FileManager.default.removeItem(at: tempCopy)
    try FileManager.default.createDirectory(at: tempCopy, withIntermediateDirectories: false)
    let preview = try await TransferPreview.load(from: .remote(source, ""), to: .local(tempCopy))
    let filtered = try await preview.matching(action: .create, query: "Leia-me.txt")
    let additions = try await preview.selectAdditions(filtered)
    guard additions.count == 1, additions.bytes < 4096 else { throw Failure("Wrong selection") }
    let reviewed = try await additions.prepare()
    try await model.startAdditions(reviewed)
    guard let copy = model.copies[ids[0]], copy.indicatorPaths == ["Leia-me.txt"] else {
      throw Failure("Missing reviewed copy")
    }
    do {
      try await model.startAdditions(reviewed)
      throw Failure("Busy review accepted", 400)
    } catch let failure as Failure where failure.message == L("Volume ocupado.") {}
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(50)) }
    guard try FileManager.default.contentsOfDirectory(atPath: tempCopy.path) == ["Leia-me.txt"],
      try Data(contentsOf: tempCopy.appendingPathComponent("Leia-me.txt")).count
        == additions.bytes
    else { throw Failure("Reviewed copy failed") }
    try FileManager.default.removeItem(at: tempCopy)
    print("PASS filtered additions, busy refusal and transfer indicators")
    #if DEBUG
      try await exerciseCopyQueue(model, source: source, under: tempCopy)
      try FileManager.default.removeItem(at: tempCopy)
    #endif
  }

  @MainActor private func exerciseReopenAndEject(_ model: Manager, ids: [UUID]) async throws {
    if let idle = ProcessInfo.processInfo.environment["MOUNTLY_IDLE"].flatMap(Int.init) {
      print("Ready for measurements")
      try await Task.sleep(for: .seconds(idle))
    }
    let delegate = AppDelegate()
    guard !delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false),
      let first = model.settings, first.isVisible
    else { throw Failure("Reopen should show settings") }
    model.preferences()
    guard !delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true),
      first === model.settings, first.isVisible
    else { throw Failure("Duplicate settings") }
    try capture(Panel(model: model, closePanel: {}), "connections")
    try capture(Preferences(model: model, showFinderSettings: true), "preferences")
    first.close()
    guard NSApp.activationPolicy() == .accessory else {
      throw Failure("Dock icon enabled after opening settings")
    }
    let url = model.mounts[ids[0]]!
    guard model.bridges[ids[0]]?.isLocal == true,
      try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
    else { throw Failure("Expected a local disk") }
    try await Mount.ejectImage(url, owner: model.bridges[ids[0]])
    for _ in 0..<50 where model.mounts[ids[0]] != nil {
      try await Task.sleep(for: .milliseconds(100))
    }
    guard model.mounts[ids[0]] == nil, model.mounts[ids[1]] != nil,
      try await !Mount.isMounted(url)
    else {
      throw Failure("External eject failed")
    }
    guard let demo = model.profiles.first else { throw Failure("Missing profile") }
    var updated = try model.account(for: demo)
    updated.profile.name += " Edit"
    try model.save(updated)
    try model.remove(ids[0])
    let failedPath = "Drafts/keep-me.bin"
    model.changed(
      ids[1], UploadEvent(id: UUID(), path: failedPath, stage: .refused(L("Destino modificado."))))
    guard let warning = model.saveWarnings[ids[1]]?.items.first else {
      throw Failure("Missing Finder warning before eject")
    }
    try await model.shortcutEject(ids[1])
    guard model.mounts[ids[1]] == nil else { throw Failure("Shortcut failed to eject") }
    guard let alternate = model.profiles.first else { throw Failure("Missing second profile") }
    model.mount(alternate, local: true)
    for _ in 0..<150 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard model.bridges[ids[1]]?.isLocal == true else { throw Failure("Local override") }
    await model.remountLocal(ids[1])
    for _ in 0..<150 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard model.bridges[ids[1]]?.isLocal == true, model.profiles.first?.localDisk != true else {
      throw Failure("Remount changed the saved preference")
    }
    model.changed(ids[1], UploadEvent(id: UUID(), path: failedPath, stage: .confirmed))
    guard model.saveWarnings[ids[1]]?.items.first?.id == warning.id,
      model.issues[ids[1]] == warning.issue, model.menuNeedsAttention
    else { throw Failure("Remount or unrelated receipt hid an unresolved write") }
    model.dismissSaveWarning(ids[1], warning: warning.id)
    guard model.saveWarnings[ids[1]] == nil else { throw Failure("Warning still visible") }
    print("PASS unresolved Finder warning survives eject, local override and remount")
    guard model.favorites(ids[1]) == ["Exemplos"], let root = model.mounts[ids[1]],
      let visible = try await model.bridges[ids[1]]?.favoritePath("Exemplos"),
      try await FavoriteFolders.resolve(visible, under: root).lastPathComponent == "Exemplos"
    else { throw Failure("Missing favorite after remount") }
    model.pin(ids[1], path: "Exemplos", enabled: false)
    guard model.favorites(ids[1]).isEmpty else { throw Failure("Favorite removal failed") }
    await model.eject(ids[1])
    try model.remove(ids[1])
    print(
      "PASS • no Dock icon, two mounts, local disk, external eject, override, remount, settings, edit and remove"
    )
  }
#endif
