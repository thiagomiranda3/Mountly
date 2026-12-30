#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor enum DAVRenameProbe {
    static func run(_ model: Manager, port: Int) async throws {
      var profile = Profile()
      profile.name = "Studio " + String(profile.id.uuidString.prefix(6))
      profile.kind = .dav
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
        throw Failure("DAV test mount unavailable")
      }
      do {
        try await exercise(model, bridge: bridge)
      } catch {
        await model.eject(id)
        if model.mounts[id] == nil { try? model.remove(id) }
        throw error
      }
      await model.eject(id)
      guard model.mounts[id] == nil else { throw Failure("DAV mount was not ejected") }
      try model.remove(id)
      print(
        "PASS DAV rename selection, preview, single confirmation, recovery history and ejection")
    }

    private static func exercise(_ model: Manager, bridge: Bridge) async throws {
      let storage = bridge.storage
      let id = storage.profile.id
      let owner = try MountedOrigin(model, id: id)
      let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: base) }
      let state = DAVRenameModel(
        model: model, origin: owner, storage: storage,
        directory: "Studio", base: base)

      func shot(_ name: String, compact: Bool = false) throws {
        try capture(
          DAVRenameView(state: state).frame(
            width: compact ? 640 : 716,
            height: compact ? 480 : 534), "rename-" + name)
      }
      state.start()
      await state.waitForJob()
      guard state.folder?.files.count == 70, state.selection.isEmpty, state.issue == nil else {
        throw Failure("No initial DAV folder " + (state.issue ?? ""))
      }
      state.selection = [0, 1, 2]
      state.rule.prefix = "2026-"
      state.rule.suffix = "-v2"
      try shot("selection")
      try shot("compact", compact: true)
      state.preview()
      guard case .preview(let plan) = state.screen, plan.pairs.count == 3 else {
        throw Failure("Missing DAV rename preview")
      }
      try shot("preview")
      state.review()
      await state.waitForJob()
      guard case .reviewed(let approved) = state.screen else {
        throw Failure("Missing DAV content review " + (state.issue ?? ""))
      }
      try shot("verified")
      state.execute(approved)
      state.execute(approved)
      await state.waitForJob()
      guard case .report(let result) = state.screen, result.confirmed == 1,
        result.uncertain == 1, state.issue != nil, model.working[id] == nil
      else {
        throw Failure("Ambiguous DAV operation lost " + (state.issue ?? ""))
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
        throw Failure("Cannot check ambiguous MOVE")
      }
      try shot("observed", compact: true)
    }
  }
#endif
