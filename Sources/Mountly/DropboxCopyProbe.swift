#if DEBUG
  import AppKit
  import MountCore

  @MainActor enum DropboxCopyProbe {
    private static func render(_ flow: DropboxCopyWindow, _ name: String) async throws {
      try await Task.sleep(for: .milliseconds(60))
      guard let host = flow.window.contentView, host.frame.width <= 550, host.frame.height <= 610
      else {
        throw Failure("Dropbox copy window size")
      }
      host.layoutSubtreeIfNeeded()
      try capture(
        DropboxCopyView(flow: flow).frame(width: host.frame.width, height: host.frame.height),
        "dropbox-copy-" + name)
    }

    private static func settle(_ flow: DropboxCopyWindow, at label: String? = nil) async throws {
      for _ in 0..<1300 {
        if let label {
          guard flow.working else { break }
          if flow.activity == label, let value = flow.fraction, value > 0 && value < 0.98 { return }
        } else if !flow.working {
          return
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw Failure("Missing Dropbox progress or completion")
    }

    static func exercise(_ model: Manager, port: UInt16) async throws {
      var profile = Profile()
      profile.name = "Mountly Lab"
      profile.kind = .dropbox
      let draft = Account(profile)
      let folder = URL.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      try await CloudCopyWindowsProbe.exercise(model, service: .dropbox, in: folder)
      let approval = try CloudApproval.preview(for: draft, base: folder, dropboxPort: port)
      let mounted = try approval.confirming(draft)
      let source = folder.appendingPathComponent("Material.bin")
      var data = Data()
      let block = Data(0...255)
      for _ in 0..<20480 { data.append(block) }
      data.append(Data(0..<17))
      try data.write(to: source, options: .withoutOverwriting)
      let nested = ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FOLDERS"] != nil
      let rootModes = [
        "stale", "ok", "lost", "damage", "race", "before", "holdfinal", "ejectreview",
        "pausebrowser", "paused", "holdbefore", "holdconfirm", "holdread",
      ]
      for mode in nested ? ["ordinary", "shared", "moved"] : rootModes {
        var account = mounted
        if nested { account.profile.root = "Espaço \(mode)/Férias" }
        if mode == "ok" { account.profile.bandwidth = 1536 }
        var calls = 0
        var challenge = ""
        let flow = DropboxCopyWindow(model, connection: Summary(account.profile)) {
          calls += 1
          if mode == "stale" && calls == 4 { throw ProfileList.mismatch }
          return account
        }
        let records = folder.appendingPathComponent("records-" + mode)
        flow.probeBase = records
        let volume = folder.appending(path: "mounted", directoryHint: .isDirectory)
        model.previewCopyMount(flow.connection.id, at: volume)
        defer { model.previewCopyMount(flow.connection.id, at: nil) }
        guard let mount = model.mountInstances[flow.connection.id] else {
          throw Failure("Missing preview mount")
        }
        _ = try model.copyWindows.resolve(flow.connection, mount: mount) { flow }
        defer { flow.window.close() }
        flow.previewBrowser = { url in
          guard url.host == "www.dropbox.com", url.scheme == "https",
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let value = parts.queryItems?.first(where: { $0.name == "code_challenge" })?.value
          else { return false }
          challenge = value
          return true
        }
        if mode == "ok" { try await render(flow, "select") }
        flow.preview(source)
        guard model.busy, !flow.windowShouldClose(flow.window) else {
          throw Failure("Replacement during upload")
        }
        try await settle(flow)
        guard flow.selection != nil, flow.issue.isEmpty else { throw Failure("No copy selection") }
        flow.name = "Relatório \(mode) 😀.bin"
        if mode == "ok" { try await render(flow, "selected") }
        if mode == "before" {
          flow.compare()
          flow.compare()
          try await settle(flow)
          guard calls == 2, challenge.isEmpty, flow.selection == nil,
            case .comparison(.missing) = flow.step
          else { throw Failure("Unexpected permission or result for absent name") }
          guard flow.comparing,
            flow.window.title == L("Conferir cópia no Dropbox") + " · Mountly Lab · Mountly"
          else {
            throw Failure("Wrong comparison heading")
          }
          try await render(flow, "missing")
          flow.startOver()
          flow.compare()
          guard !flow.comparing, flow.name.isEmpty, !flow.working, calls == 2,
            flow.window.title == L("Enviar cópia ao Dropbox") + " · Mountly Lab · Mountly"
          else {
            throw Failure("Previous comparison still active")
          }
          continue
        }
        flow.authorize()
        try await settle(flow)
        guard case .browser = flow.step, !challenge.isEmpty else {
          throw Failure("Missing consent")
        }
        if mode == "ok" { try await render(flow, "browser") }
        flow.code = "gui" + mode + "|" + challenge
        if mode == "pausebrowser" {
          model.invalidateSessions()
          flow.confirmAccount()
          guard !flow.working, calls == 2, flow.code.isEmpty, flow.selection != nil,
            !flow.issue.isEmpty, case .selection = flow.step
          else { throw Failure("Kept a stale Dropbox browser approval") }
          continue
        }
        flow.confirmAccount()
        try await settle(flow)
        guard case .review = flow.step, flow.code.isEmpty, calls == 3 else {
          throw Failure("Missing review")
        }
        if mode == "ok" { try await render(flow, "review") }
        if nested {
          guard flow.folderPath == "/" + account.profile.root,
            flow.fullPath == "/" + account.profile.root + "/" + flow.name,
            case .review(let permit) = flow.step, permit.shared == (mode == "shared"),
            !flow.sharedConfirmed, flow.canSend == !permit.shared
          else { throw Failure("Wrong identity or stale permission for a shared folder") }
          if permit.shared {
            flow.send()
            guard calls == 3, !flow.working else { throw Failure("Missing shared folder consent") }
            try await render(flow, "shared-review")
            let saved = flow.name
            flow.name = String(repeating: "W", count: 248) + ".bin"
            try await render(flow, "shared-long")
            flow.name = saved
            flow.sharedConfirmed = true
            guard flow.canSend else { throw Failure("Blocked explicit confirmation") }
          }
        }
        if mode == "paused" {
          model.invalidateSessions()
          flow.send()
          guard !flow.working, calls == 3, flow.selection != nil,
            !flow.issue.isEmpty, case .selection = flow.step
          else { throw Failure("Kept a stale Dropbox copy permission") }
          continue
        }
        if mode == "ejectreview" {
          await model.receivedUnmount(volume)
          flow.send()
          flow.authorize()
          guard flow.detached, !flow.working, flow.selection == nil, flow.code.isEmpty,
            case .selection = flow.step, calls == 3
          else { throw Failure("Retained write permission after ejection") }
          try await render(flow, "ejected-review")
          continue
        }
        flow.send()
        flow.send()
        if mode.hasPrefix("hold") {
          guard let signals = ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_SIGNALS"] else {
            throw Failure("Missing server signal directory")
          }
          let marker = URL(fileURLWithPath: signals).appendingPathComponent(mode)
          for _ in 0..<500 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(5))
          }
          guard flow.working, FileManager.default.fileExists(atPath: marker.path) else {
            throw Failure("Missing expected pause in Dropbox request")
          }
          if mode == "holdfinal" {
            await model.receivedUnmount(volume)
          } else {
            model.invalidateSessions()
            model.invalidateSessions()
          }
        }
        if mode == "ok" {
          try await settle(flow, at: L("Enviando cópia ao Dropbox…"))
          try await render(flow, "upload")
          try await settle(flow, at: L("Conferindo o conteúdo no Dropbox…"))
          try await render(flow, "checking")
        }
        try await settle(flow)
        guard flow.activity.isEmpty, flow.fraction == nil else {
          throw Failure("Stale Dropbox progress after completion")
        }
        if mode == "holdbefore" {
          flow.send()
          guard calls == 4, !flow.working, !flow.issue.isEmpty, case .selection = flow.step,
            flow.selection?.name == source.lastPathComponent, !flow.detached,
            try await CloudCopyRecord.count(for: flow.connection.id, base: records) == 0
          else { throw Failure("Stale upload or lost source after network change") }
          try await render(flow, "network")
          continue
        }
        guard calls == 4, (flow.selection != nil) == (mode == "race"),
          flow.windowShouldClose(flow.window)
        else {
          throw Failure("Unexpected repeat or retained file")
        }
        if mode == "race" || mode == "stale" {
          guard case .selection = flow.step, !flow.issue.isEmpty else {
            throw Failure("Unexpected copy after change")
          }
        } else {
          let expected: DropboxCopyPermit.Outcome =
            ["ok", "ordinary", "shared"].contains(mode)
            ? .created : mode == "lost" ? .matchingWithoutReceipt : .uncertain
          guard case .result(let outcome) = flow.step, outcome == expected else {
            throw Failure("Unexpected result for \(mode)")
          }
        }
        if mode == "holdconfirm" || mode == "holdread" {
          model.invalidateSessions()
          flow.send()
          guard !flow.detached, !flow.working, flow.showsOutcome, flow.issue.isEmpty,
            try await CloudCopyRecord.count(for: flow.connection.id, base: records) == 1
          else { throw Failure("Lost snapshot after network change") }
          continue
        }
        if mode == "holdfinal" {
          flow.compare()
          flow.send()
          guard flow.detached, !flow.working, flow.showsOutcome,
            try await CloudCopyRecord.count(for: flow.connection.id, base: records) == 1,
            try Data(contentsOf: source) == data
          else { throw Failure("Lost uncertain upload after ejection") }
          try await render(flow, "ejected")
          continue
        }
        try await render(flow, mode)
        if nested {
          if mode == "moved" {
            flow.compare()
            try await settle(flow)
            guard !flow.issue.isEmpty, case .comparison(nil) = flow.step,
              try await CloudCopyRecord.count(for: flow.connection.id, base: records) == 1
            else { throw Failure("Followed the replacement folder") }
            try await render(flow, "moved-conflict")
          }
          flow.startOver()
          guard flow.folderPath.isEmpty, !flow.sharedConfirmed, !flow.canSend else {
            throw Failure("Leaked a previous confirmation")
          }
        }
        if ["lost", "damage", "race"].contains(mode) {
          flow.compare()
          flow.compare()
          try await settle(flow)
          let expected: DropboxCopyReview.Result = mode == "race" ? .differs : .matches
          guard calls == 5, flow.selection == nil, case .comparison(let state) = flow.step,
            state == expected, flow.issue.isEmpty
          else { throw Failure("Unexpected read-only comparison") }
          try await render(flow, mode + "-compare")
          if mode == "lost" {
            flow.compare()
            try await settle(flow)
            guard calls == 6, case .comparison(nil) = flow.step, !flow.issue.isEmpty else {
              throw Failure("Stale match after a truncated download")
            }
            try await render(flow, "recheck-lost")
            flow.compare()
            try await settle(flow)
            guard case .comparison(.matches) = flow.step, flow.issue.isEmpty else {
              throw Failure("Manual confirmation after a network failure")
            }
            flow.compare()
            flow.stop()
            try await settle(flow)
            guard case .comparison(nil) = flow.step, flow.issue.isEmpty else {
              throw Failure("Stale match after cancellation")
            }
          }
        }
        if mode == "damage" {
          let name = flow.name
          flow.window.close()
          let modified = Data(repeating: 90, count: data.count)
          try modified.write(to: source, options: .atomic)
          let restored = DropboxCopyWindow(model, connection: Summary(account.profile)) { account }
          var approvals = 0
          restored.previewBrowser = { _ in
            approvals += 1
            return false
          }
          try await CloudCopyHistoryProbe.exercise(
            restored, model: model, records: records, expected: name,
            edited: source, original: data, grants: { approvals },
            selectClient: nil, render: { try await render(restored, $0) })
          guard try Data(contentsOf: source) == modified else {
            throw Failure("Dropbox verification changed the local edit")
          }
          try data.write(to: source, options: .atomic)
        }
        guard try Data(contentsOf: source) == data else { throw Failure("Local file changed") }
      }
      guard model.copyWindows.isEmpty else { throw Failure("Retained upload window") }
      print(
        "PASS private Dropbox copy window, new connection check at confirmation, double click, lost response and readback damage"
      )
    }
  }
#endif
