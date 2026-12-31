#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor enum BatchNameProbe {
    static func run(_ model: Manager, port: Int, s3Prefix: String?) async throws {
      var profile = Profile()
      profile.name = "Studio " + String(profile.id.uuidString.prefix(6))
      if let s3Prefix {
        guard UUID(uuidString: s3Prefix) != nil else { throw Failure("Invalid test prefix") }
        profile.kind = .s3
        profile.root = s3Prefix
        profile.bucket = "mountly-test"
      } else {
        profile.kind = .dav
      }
      profile.host = "127.0.0.1"
      profile.port = port
      profile.allowPlain = true
      profile.user = "fixture"
      profile.localDisk = false
      // A visible mount can trigger unsolicited directory walks by
      // other processes. Isolate the window's traffic in this test.
      profile.hiddenInFinder = true
      profile.readOnly = false
      try model.save(Account(profile, secret: "test-only"))
      let id = profile.id
      model.mount(Summary(profile))
      for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      guard let bridge = model.bridges[id], !bridge.isLocal, let point = model.mounts[id] else {
        throw Failure("Batch test mount unavailable")
      }
      var info = statfs()
      guard statfs(point.path, &info) == 0, info.f_flags & UInt32(MNT_DONTBROWSE) != 0 else {
        throw Failure("Expected a mounted network volume hidden from browsing")
      }
      let operation: BatchNameOperation
      if s3Prefix != nil {
        operation =
          ProcessInfo.processInfo.environment["MOUNTLY_S3_RENAME_UI"] == "1"
          ? .renameS3 : .duplicateS3
      } else if ProcessInfo.processInfo.environment["MOUNTLY_DAV_DUPLICATE_UI"] == "1" {
        operation = .duplicateDAV
      } else {
        operation = .renameDAV
      }
      do {
        var selected: URL?
        await model.reveal(id) { selected = $0 }?.value
        guard selected == point else { throw Failure("Open in Finder did not target this mount") }
        try await exercise(model, bridge: bridge, operation: operation)
      } catch {
        await model.eject(id)
        if model.mounts[id] == nil { try? model.remove(id) }
        throw error
      }
      await model.eject(id)
      guard model.mounts[id] == nil, model.reveal(id, open: { _ in }) == nil else {
        throw Failure("Test mount was still available after ejection")
      }
      try model.remove(id)
      print(
        "PASS " + operation.provider.rawValue + (operation.duplicating ? " duplicate" : " rename")
          + " selection, preview, single confirmation, recovery history and ejection")
    }

    /// Issue real filesystem operations from a dispatch worker. The server
    /// has accepted the first write and will not answer it until we finish.
    private static func readMountedSibling(_ point: URL, s3: Bool) async throws {
      guard let path = ProcessInfo.processInfo.environment["MOUNTLY_BATCH_FOREGROUND"] else {
        return
      }
      let folder = URL(filePath: path, directoryHint: .isDirectory)
      guard folder.lastPathComponent.hasPrefix("mountly-batch-read-") else {
        throw Failure("Invalid read barrier")
      }
      let ready = folder.appending(path: "pending")
      let release = folder.appending(path: "release")
      defer { try? Data().write(to: release, options: .withoutOverwriting) }
      let deadline = ContinuousClock.now + .seconds(15)
      while !FileManager.default.fileExists(atPath: ready.path) {
        guard ContinuousClock.now < deadline else {
          throw Failure("Batch write did not reach server")
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      let start = ContinuousClock.now
      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
          done.resume(
            with: Result {
              let directory = point.appending(
                path: s3 ? "lost" : "Studio", directoryHint: .isDirectory)
              let name = "Photo-00.jpg"
              let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
              let data = try Data(contentsOf: directory.appending(path: name))
              guard names.contains(name),
                data == Data(repeating: 3, count: s3 ? 128_000 : 131_072)
              else { throw Failure("Wrong bytes from the mounted sibling") }
            })
        }
      }
      let elapsed = start.duration(to: .now)
      guard elapsed < .seconds(10) else { throw Failure("Read blocked behind a batch write") }
      print("PASS foreground mounted read", s3 ? "S3" : "DAV", elapsed)
    }

    private static func exercise(_ model: Manager, bridge: Bridge, operation: BatchNameOperation)
      async throws
    {
      let storage = bridge.storage
      let id = storage.profile.id
      let owner = try MountedOrigin(model, id: id)
      let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: base) }
      let s3 = storage.profile.kind == .s3
      let copy = operation.duplicating
      let another = copy && ProcessInfo.processInfo.environment["MOUNTLY_BATCH_FOLDER_UI"] == "1"
      let prefix =
        (another ? "folder-" : "")
        + (copy ? (s3 ? "duplicate-" : "dav-duplicate-") : (s3 ? "s3-rename-" : "rename-"))
      let state = BatchNameModel(
        model: model, origin: owner, storage: storage,
        directory: s3 ? "lost" : "Studio", operation: operation, base: base)

      guard state.duplicating == copy else { throw Failure("Wrong batch mode") }
      if copy {
        let before = storage.transportHealth.requests
        try capture(
          RecoveryCenter(model: model, bridge: bridge, back: {}).padding(16).frame(width: 368),
          prefix + "center")
        try capture(
          RecoveryCenter(model: model, bridge: bridge, back: {}).padding(16).frame(width: 335),
          prefix + "center-compact")
        guard before == storage.transportHealth.requests else {
          throw Failure("Recovery center contacted server")
        }
      }
      func shot(_ name: String, compact: Bool = false) throws {
        try capture(
          BatchNameView(state: state).frame(
            width: compact ? 640 : 716,
            height: compact ? 480 : 534), prefix + name)
      }
      state.start()
      await state.waitForJob()
      guard state.folder?.files.count == 70, state.selection.isEmpty, state.issue == nil else {
        throw Failure("No initial batch folder " + (state.issue ?? ""))
      }
      state.selection = [0, 1, 2]
      let name = s3 ? "Revisão + #1" : "Invoices"
      let target = another ? state.directory + "/" + name : nil
      if another {
        func choose(_ url: URL?) async throws {
          let panel = HeldFilePanel()
          state.chooseDestination(panel)
          try await panel.waitUntilShown()
          panel.finish(url)
          await state.waitForJob()
          guard state.selection == [0, 1, 2], model.filePanels[id] == nil else {
            throw Failure("Stale chooser or lost selection")
          }
        }
        let source = owner.root.appending(path: state.directory, directoryHint: .isDirectory)
        try await choose(owner.root)
        guard state.copyTo == "" else {
          throw Failure("Cannot choose volume root " + (state.issue ?? ""))
        }
        try await choose(nil)
        guard state.copyTo == "", state.issue == nil else {
          throw Failure("Cancellation changed destination")
        }
        try await choose(source.appending(path: "Photo-00.jpg"))
        guard state.copyTo == "", state.issue != nil else {
          throw Failure("Accepted file as folder")
        }
        try await choose(URL.temporaryDirectory)
        guard state.copyTo == "", state.issue != nil else {
          throw Failure("Accepted local directory")
        }
        state.sameFolder()
        guard state.copyTo == nil && state.issue == nil else {
          throw Failure("Cannot reset folder")
        }
        try await choose(source)
        guard state.copyTo == nil, state.issue == nil else {
          throw Failure("Unexpected source folder")
        }
        try await choose(source.appending(path: name, directoryHint: .isDirectory))
        guard state.copyTo == target, state.issue == nil else {
          throw Failure("Wrong copy destination " + (state.issue ?? ""))
        }
      }
      state.rule.prefix = another ? "" : copy ? "new-" : "2026-"
      state.rule.suffix = copy ? "" : "-v2"
      try shot("selection")
      try shot("compact", compact: true)
      state.preview()
      await state.waitForJob()
      guard case .preview(let plan) = state.screen, plan.pairs.count == 3, plan.copyTo == target,
        !another || plan.pairs.allSatisfy({ $0.from.name.utf8.elementsEqual($0.to.utf8) })
      else {
        throw Failure("Missing name preview " + (state.issue ?? ""))
      }
      try shot("preview")
      state.review()
      await state.waitForJob()
      guard case .reviewed(let approved) = state.screen else {
        throw Failure("Missing content review " + (state.issue ?? ""))
      }
      try shot("verified")
      state.execute(approved)
      state.execute(approved)
      guard let point = model.mounts[id] else { throw Failure("No mounted test volume") }
      do {
        try await readMountedSibling(point, s3: s3)
      } catch {
        state.cancel()
        await state.waitForJob()
        throw error
      }
      await state.waitForJob()
      guard case .report(let result) = state.screen, result.confirmed == 1, result.copyTo == target,
        result.uncertain == 1, state.issue != nil, model.working[id] == nil
      else {
        throw Failure("Ambiguous batch operation lost " + (state.issue ?? ""))
      }
      if ProcessInfo.processInfo.environment["MOUNTLY_BATCH_FOREGROUND"] != nil {
        let requests = storage.transportHealth.requests
        try await Task.sleep(for: .milliseconds(350))
        // Trigger a delayed volume metadata lookup even on a quiet desktop.
        let iconPath = point.appending(path: ".VolumeIcon.icns").path
        let exists = await withCheckedContinuation { done in
          DispatchQueue.global(qos: .userInitiated).async {
            done.resume(returning: FileManager.default.fileExists(atPath: iconPath))
          }
        }
        guard !exists else { throw Failure("Unexpected test volume icon") }
        try await Task.sleep(for: .milliseconds(900))
        let extra = storage.transportHealth.requests - requests
        guard storage.activeReservations == 0, extra == 0 else {
          throw Failure("Activity after interrupted batch: \(extra) requests")
        }
        print(
          "PASS no active reservation or extra requests after batch",
          s3 ? "S3" : "DAV", "1250 ms")
      }
      try shot("result")
      state.history()
      await state.waitForJob()
      guard case .history(let page) = state.screen, page.records.count == 1,
        let first = page.records.first
      else { throw Failure("No rename history " + (state.issue ?? "")) }
      try shot("history")
      state.report(first)
      await state.waitForJob()
      guard case .report(let reopened) = state.screen, reopened.uncertain == 1,
        reopened.copyTo == target
      else {
        throw Failure("Cannot load rename journal")
      }
      state.observe(reopened)
      await state.waitForJob()
      guard state.message != nil && state.issue == nil else {
        throw Failure("Cannot check ambiguous operation")
      }
      if copy {
        guard
          state.message
            == L(
              "Os dois arquivos têm o conteúdo conferido. A consulta não identifica quem criou a cópia."
            )
        else {
          throw Failure("Unexpected duplicate observation")
        }
      }
      try shot("observed", compact: true)
      do {
        let recovery = BatchNameModel(
          model: model, origin: owner, storage: storage, directory: "", operation: operation,
          history: true, base: base)
        recovery.start()
        await recovery.waitForJob()
        recovery.report(first)
        await recovery.waitForJob()
        recovery.remaining()
        await recovery.waitForJob()
        guard case .preview(let resumed) = recovery.screen,
          resumed.path == state.directory, resumed.copyTo == target,
          resumed.pairs == [reopened.pairs[2]],
          resumed.predecessor?.url == reopened.url
        else {
          throw Failure("Wrong continuation " + (recovery.issue ?? ""))
        }
        try capture(
          BatchNameView(state: recovery).frame(width: 640, height: 480),
          prefix + "remainder")
        recovery.select()
        guard case .report(let previous) = recovery.screen, previous.url == reopened.url else {
          throw Failure("Lost previous batch on back")
        }
        recovery.remaining()
        await recovery.waitForJob()
        recovery.review()
        await recovery.waitForJob()
        guard case .reviewed(let second) = recovery.screen,
          second.preview.pairs == [reopened.pairs[2]]
        else { throw Failure("No continuation review " + (recovery.issue ?? "")) }
        recovery.execute(approved)
        guard !recovery.busy else { throw Failure("Accepted stale approval") }
        recovery.execute(second)
        recovery.execute(second)
        await recovery.waitForJob()
        guard case .report(let copy) = recovery.screen, copy.complete, copy.pairs.count == 1,
          copy.directory == state.directory, copy.copyTo == target, recovery.issue == nil
        else {
          throw Failure("Did not resume " + (recovery.issue ?? ""))
        }
        recovery.report(first)
        await recovery.waitForJob()
        guard case .report(let old) = recovery.screen, old.continued, !old.canContinue,
          old.uncertain == 1
        else { throw Failure("Original batch not retired") }
        try capture(
          BatchNameView(state: recovery).frame(width: 640, height: 480),
          prefix + "continued")
        let requests = storage.transportHealth.requests
        recovery.continuation()
        await recovery.waitForJob()
        guard case .report(let linked) = recovery.screen, linked.url == copy.url, linked.complete,
          requests == storage.transportHealth.requests
        else {
          throw Failure("Cannot find continuation locally")
        }
      }
    }
  }
#endif
