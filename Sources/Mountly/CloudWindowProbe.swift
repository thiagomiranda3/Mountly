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

    private static func dropbox(_ model: Manager, base: URL) async throws {
      let mock = LoginSample(base: base)
      var profile = Profile()
      profile.kind = .dropbox
      profile.name = "Dropbox"
      let flow = CloudLoginWindow(model, account: Account(profile))
      var browserStarts = 0
      flow.previewBrowser = { url in
        guard url.host == "www.dropbox.com", !url.absoluteString.contains("write") else {
          return false
        }
        browserStarts += 1
        return true
      }
      flow.previewExchange = { try await mock.load($0, library: nil) }
      model.cloudWindow = flow
      defer { flow.window.close() }
      flow.start()
      try await render(flow, "login-dropbox")
      guard !flow.canStart, browserStarts == 0, !flow.working else {
        throw Failure("Missing app key opened a browser")
      }
      flow.appKeyText = "exampleAppKey123"
      flow.start()
      flow.start()
      guard case .enterCode = flow.phase, browserStarts == 1 else {
        throw Failure("Expected one consent")
      }
      try await render(flow, "login-dropbox-code")
      flow.code = "example"
      flow.cancel()
      guard flow.code.isEmpty, mock.count == 0 else { throw Failure("Unused code was retained") }
      for number in 1...3 {
        flow.start()
        flow.code = "example"
        flow.submit()
        flow.submit()
        try await wait { mock.count == number }
        if number == 1 { flow.cancel() }
        try await wait { !flow.working }
        guard flow.code.isEmpty, flow.draft.cloudAddress == nil else {
          throw Failure("Unapproved code or identity retained")
        }
        if number == 1 {
          guard case .introduction = flow.phase else { throw Failure("Late consent accepted") }
        }
        if number == 2 {
          guard case .failed = flow.phase else { throw Failure("Missing consent error") }
        }
      }
      guard case .review = flow.phase else { throw Failure("Missing Dropbox identity") }
      try await render(flow, "login-dropbox-review")
      flow.confirm()
      guard flow.draft.cloudAddress == "teste@example.invalid", flow.draft.profile.readOnly,
        flow.draft.dropboxAppKey == "exampleAppKey123", flow.appKeyText.isEmpty
      else {
        throw Failure("Expected a read-only draft")
      }
      try await render(flow, "login-dropbox-editor")
      flow.again(flow.draft)
      guard flow.canStart, !flow.canRevoke else {
        throw Failure("Revocation offered for an unsaved draft")
      }
      flow.start()
      flow.code = "example"
      flow.submit()
      try await wait { mock.count == 4 }
      flow.window.close()
      try await wait { model.cloudWindow == nil && !flow.working }
      guard flow.code.isEmpty, !model.profiles.contains(where: { $0.id == profile.id }) else {
        throw Failure("Closing login changed stored credentials")
      }
      print("PASS Dropbox explicit public client, code, cancel, duplicate submit, review and close")
    }

    private static func sharePointSite(_ model: Manager, base: URL) async throws {
      var profile = Profile()
      profile.kind = .onedrive
      profile.name = "Equipe"
      let calls = Mutex(0)
      let logins = Mutex(0)
      let flow = CloudLoginWindow(
        model, account: Account(profile),
        sites: { _, site in
          let first = calls.withLock {
            $0 += 1; return $0 == 1
          }
          if first { try? await Task.sleep(for: .seconds(6)) }
          return try await .preview(site: site)
        },
        login: { draft, id in
          let first = logins.withLock {
            $0 += 1; return $0 == 1
          }
          return try .preview(for: draft, base: base, library: first ? nil : id)
        })
      model.cloudWindow = flow
      defer { flow.window.close() }
      flow.selectLibrary = true
      flow.libraryText = "https://exemplo.sharepoint.com/sites/Equipe"
      try await render(flow, "login-site")
      guard flow.canStart, calls.withLock({ $0 == 0 }) else {
        throw Failure("Site lookup needs explicit consent")
      }
      flow.start()
      flow.start()
      try await wait { calls.withLock { $0 == 1 } }
      flow.cancel()
      try await wait { !flow.working }
      guard case .introduction = flow.phase else { throw Failure("Late catalog after cancel") }
      for attempt in 1...2 {
        flow.start()
        try await wait { !flow.working }
        guard case .libraries = flow.phase, flow.libraries.count == 2, flow.selectedLibrary == nil,
          flow.libraryFilter.isEmpty, flow.draft.cloudAddress == nil
        else { throw Failure("Unexpected library default") }
        flow.connectLibrary()
        guard !flow.working else { throw Failure("Connected before selection") }
        flow.selectedLibrary = flow.libraries[0].id
        flow.libraryFilter = "Sháred"
        guard flow.selectedLibrary == nil, flow.libraries.count == 1,
          let library = flow.libraries.first, library.title == "Projetos"
        else { throw Failure("Filter did not reset the library selection") }
        flow.libraryFilter = ""
        flow.selectedLibrary = library.id
        if attempt == 1 { try await render(flow, "login-libraries") }
        flow.connectLibrary()
        flow.connectLibrary()
        try await wait { !flow.working }
        if attempt == 1 {
          guard case .failed = flow.phase, flow.draft.cloudAddress == nil else {
            throw Failure("Switched to a different drive")
          }
        }
      }
      guard case .review = flow.phase, flow.draft.cloudAddress == nil,
        calls.withLock({ $0 == 3 }), logins.withLock({ $0 == 2 })
      else { throw Failure("Unexpected site login count or early confirmation") }
      flow.confirm()
      guard case .editing = flow.phase, flow.draft.usesSharePoint,
        flow.draft.cloudDestination?.contains("Shared Documents") == true,
        flow.libraryText.isEmpty, !model.profiles.contains(where: { $0.id == profile.id })
      else { throw Failure("Library confirmation saved or lost the draft") }
      print("PASS SharePoint site lookup, cancel, filter, mismatched login and explicit review")
    }

    static func exercise(_ model: Manager) async throws {
      let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: base) }
      try await dropbox(model, base: base)
      try await sharePointSite(model, base: base.appending(path: "Cloud.noindex"))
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
