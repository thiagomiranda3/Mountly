#if DEBUG
  import AppKit
  import MountCore
  import Synchronization

  private final class LoginSample: Sendable {
    let calls = Mutex(0)
    let base: URL
    init(base: URL) { self.base = base }
    func load(_ draft: Account, library: SharePointID?) async throws -> CloudApproval {
      let index = calls.withLock { value in
        value += 1
        return value
      }
      if index == 1 || index == 4 {
        // Return a late approved result even on cancellation.
        try? await Task.sleep(for: .seconds(6))
      }
      if index == 2 { throw Failure("Fixture") }
      return try .preview(for: draft, base: base, library: library)
    }
    var count: Int { calls.withLock { $0 } }
  }

  @MainActor enum CloudWindowProbe {
    static func wait(_ ready: () -> Bool) async throws {
      for _ in 0..<250 {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw Failure("Login window failed to settle")
    }

    static func render(_ flow: CloudLoginWindow, _ name: String) async throws {
      try await Task.sleep(for: .milliseconds(65))
      guard let host = flow.window.contentView, host.frame.width <= 450, host.frame.height <= 675
      else {
        throw Failure("Bad login window geometry")
      }
      host.layoutSubtreeIfNeeded()
      if case .editing = flow.phase {
        guard let scroll = ExpansionProbe.firstScroll(host) else {
          throw Failure("Missing login form")
        }
        let rect = scroll.convert(scroll.bounds, to: host)
        guard rect.minY >= 38, host.bounds.maxY - rect.maxY >= 38,
          rect.height >= 100
        else { throw Failure("Clipped login editor \(rect) in \(host.bounds)") }
      }
      try savePreview(host, name: name)
    }

    static func exercise(_ model: Manager) async throws {
      let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: base) }
      for (provider, library) in [(Provider.drive, false), (.onedrive, false), (.onedrive, true)] {
        let mock = LoginSample(base: base.appending(path: "Cloud.noindex"))
        var profile = Profile()
        profile.kind = provider
        profile.name = "Nuvem"
        let flow = CloudLoginWindow(model, account: Account(profile), login: mock.load)
        model.cloudWindow = flow
        defer { flow.window.close() }
        let key = provider == .drive ? "login-google" : library ? "login-sharepoint" : "login-ms"
        if library {
          flow.selectLibrary = true
          flow.libraryText = "https://example.invalid"
          flow.start()
          guard flow.offersLibrary, !flow.canStart, !flow.working, mock.count == 0 else {
            throw Failure("Invalid library request started a helper")
          }
          flow.libraryText = "b!Example_Library_12345"
        }
        try await render(flow, key)
        guard !flow.window.isVisible, !flow.window.hidesOnDeactivate, mock.count == 0 else {
          throw Failure("A login started or a panel opened before user action")
        }
        flow.start()
        flow.start()
        try await wait { mock.count == 1 && model.busy }
        try await render(flow, key + "-waiting")
        flow.cancel()
        try await wait { !flow.working }
        guard case .introduction = flow.phase, flow.draft.profile == profile else {
          throw Failure("Cancellation applied a late result")
        }
        flow.start()
        try await wait { !flow.working }
        guard case .failed = flow.phase else { throw Failure("Login failure was ignored") }
        flow.start()
        try await wait { !flow.working }
        guard case .review = flow.phase, flow.draft.cloudAddress == nil else {
          throw Failure("Account was adopted before confirmation")
        }
        try await render(flow, key + "-review")
        flow.confirm()
        guard case .editing = flow.phase, flow.draft.cloudAddress == "teste@example.invalid",
          flow.draft.profile.id == profile.id, flow.draft.profile.name == profile.name,
          !model.profiles.contains(where: { $0.id == profile.id })
        else { throw Failure("Explicit approval did not return to the correct draft") }
        guard flow.draft.usesSharePoint == library, !flow.offersLibrary, flow.libraryText.isEmpty,
          !library
            || flow.draft.cloudDestination?.contains(
              "exemplo.sharepoint.com/sites/Equipe/Shared Documents") == true
        else { throw Failure("Lost the confirmed drive") }
        try await render(flow, key + "-editor")
        flow.window.setContentSize(NSSize(width: 378, height: 335))
        try await render(flow, key + "-compact")
        flow.window.setContentSize(NSSize(width: 414, height: 470))
        flow.again(flow.draft)
        if library {
          guard !flow.offersLibrary, flow.canStart else {
            throw Failure("Renewal changed the target")
          }
          try await render(flow, key + "-renew")
        }
        flow.start()
        try await wait { mock.count == 4 }
        flow.window.close()
        try await wait { model.cloudWindow == nil && !flow.working }
        guard !model.profiles.contains(where: { $0.id == profile.id }), mock.count == 4 else {
          throw Failure("A closed login saved a profile")
        }
        print(
          "PASS private login window, explicit start, cancel, retry, confirmation and close",
          library ? "SharePoint" : provider.rawValue)
      }
    }
  }
#endif
