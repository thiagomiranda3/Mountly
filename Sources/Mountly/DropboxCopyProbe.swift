#if DEBUG
  import AppKit
  import MountCore

  @MainActor enum DropboxCopyProbe {
    private static func render(_ flow: DropboxCopyWindow, _ name: String) async throws {
      try await Task.sleep(for: .milliseconds(60))
      guard let host = flow.window.contentView, host.frame.width <= 480, host.frame.height <= 610
      else {
        throw Failure("Dropbox copy window size")
      }
      host.layoutSubtreeIfNeeded()
      try capture(
        DropboxCopyView(flow: flow).frame(width: 456, height: 408), "dropbox-copy-" + name)
    }

    private static func settle(_ flow: DropboxCopyWindow) async throws {
      for _ in 0..<600 {
        if !flow.working { return }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw Failure("Dropbox copy did not settle")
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
      let approval = try CloudApproval.preview(for: draft, base: folder, dropboxPort: port)
      let account = try approval.confirming(draft)
      let source = folder.appendingPathComponent("Material.bin")
      var data = Data()
      let block = Data(0...255)
      for _ in 0..<20480 { data.append(block) }
      data.append(Data(0..<17))
      try data.write(to: source, options: .withoutOverwriting)
      for mode in ["stale", "ok", "lost", "damage", "race"] {
        var calls = 0
        var challenge = ""
        let flow = DropboxCopyWindow(model, connection: Summary(account.profile)) {
          calls += 1
          if mode == "stale" && calls == 4 { throw ProfileList.mismatch }
          return account
        }
        model.dropboxCopyWindow = flow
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
        flow.authorize()
        try await settle(flow)
        guard case .browser = flow.step, !challenge.isEmpty else {
          throw Failure("Missing consent")
        }
        if mode == "ok" { try await render(flow, "browser") }
        flow.code = "gui" + mode + "|" + challenge
        flow.confirmAccount()
        try await settle(flow)
        guard case .review = flow.step, flow.code.isEmpty, calls == 3 else {
          throw Failure("Missing review")
        }
        if mode == "ok" { try await render(flow, "review") }
        flow.send()
        flow.send()
        try await settle(flow)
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
            mode == "ok" ? .created : mode == "lost" ? .matchingWithoutReceipt : .uncertain
          guard case .result(let outcome) = flow.step, outcome == expected else {
            throw Failure("Unexpected result for \(mode)")
          }
        }
        try await render(flow, mode)
        guard try Data(contentsOf: source) == data else { throw Failure("Local file changed") }
      }
      guard model.dropboxCopyWindow == nil else { throw Failure("Retained upload window") }
      print(
        "PASS private Dropbox copy window, new connection check at confirmation, double click, lost response and readback damage"
      )
    }
  }
#endif
