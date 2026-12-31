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
      profile.readOnly = false
      try model.save(Account(profile, secret: "test-only"))
      let id = profile.id
      model.mount(Summary(profile))
      for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      guard let bridge = model.bridges[id], !bridge.isLocal, model.mounts[id] != nil else {
        throw Failure("Batch test mount unavailable")
      }
      do {
        try await exercise(model, bridge: bridge)
      } catch {
        await model.eject(id)
        if model.mounts[id] == nil { try? model.remove(id) }
        throw error
      }
      await model.eject(id)
      guard model.mounts[id] == nil else { throw Failure("Test mount was not ejected") }
      try model.remove(id)
      print(
        "PASS " + (s3Prefix == nil ? "DAV rename" : "S3 duplicate")
          + " selection, preview, single confirmation, recovery history and ejection")
    }

    private static func exercise(_ model: Manager, bridge: Bridge) async throws {
      let storage = bridge.storage
      let id = storage.profile.id
      let owner = try MountedOrigin(model, id: id)
      let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: base) }
      let state = BatchNameModel(
        model: model, origin: owner, storage: storage,
        directory: storage.profile.kind == .s3 ? "lost" : "Studio", base: base)

      let copy = storage.profile.kind == .s3
      guard state.duplicating == copy else { throw Failure("Wrong batch mode") }
      if copy {
        let before = storage.transportHealth.requests
        try capture(
          RecoveryCenter(model: model, bridge: bridge, back: {}).padding(16).frame(width: 368),
          "duplicate-center")
        try capture(
          RecoveryCenter(model: model, bridge: bridge, back: {}).padding(16).frame(width: 335),
          "duplicate-center-compact")
        guard before == storage.transportHealth.requests else {
          throw Failure("Recovery center contacted server")
        }
      }
      func shot(_ name: String, compact: Bool = false) throws {
        try capture(
          BatchNameView(state: state).frame(
            width: compact ? 640 : 716,
            height: compact ? 480 : 534), (copy ? "duplicate-" : "rename-") + name)
      }
      state.start()
      await state.waitForJob()
      guard state.folder?.files.count == 70, state.selection.isEmpty, state.issue == nil else {
        throw Failure("No initial batch folder " + (state.issue ?? ""))
      }
      state.selection = [0, 1, 2]
      state.rule.prefix = copy ? "new-" : "2026-"
      state.rule.suffix = copy ? "" : "-v2"
      try shot("selection")
      try shot("compact", compact: true)
      state.preview()
      guard case .preview(let plan) = state.screen, plan.pairs.count == 3 else {
        throw Failure("Missing name preview")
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
      await state.waitForJob()
      guard case .report(let result) = state.screen, result.confirmed == 1,
        result.uncertain == 1, state.issue != nil, model.working[id] == nil
      else {
        throw Failure("Ambiguous batch operation lost " + (state.issue ?? ""))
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
      guard case .report(let reopened) = state.screen, reopened.uncertain == 1 else {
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
      if copy {
        let recovery = BatchNameModel(
          model: model, origin: owner, storage: storage, directory: "", history: true, base: base)
        recovery.start()
        await recovery.waitForJob()
        recovery.report(first)
        await recovery.waitForJob()
        recovery.remaining()
        await recovery.waitForJob()
        guard case .preview(let resumed) = recovery.screen,
          resumed.path == "lost", resumed.pairs == [reopened.pairs[2]],
          resumed.predecessor?.url == reopened.url
        else {
          throw Failure("Wrong continuation " + (recovery.issue ?? ""))
        }
        try capture(
          BatchNameView(state: recovery).frame(width: 640, height: 480),
          "duplicate-remainder")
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
          copy.directory == "lost", recovery.issue == nil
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
          "duplicate-continued")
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
