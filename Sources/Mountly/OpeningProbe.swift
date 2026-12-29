#if DEBUG
  import AppKit
  import MountCore

  /// Two independent lifetimes for one profile. Only the first fetch,
  /// navigation and an explicit refresh may touch the loopback bucket.
  @MainActor enum OpeningProbe {
    static func run(_ model: Manager, port: Int) async throws {
      guard model.bridges.isEmpty, model.openingSessions.isEmpty, model.sessionEvents == nil else {
        throw Failure("Unexpected monitor before opening")
      }
      var p = Profile()
      p.kind = .s3
      p.name = "Explorer"
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = true
      p.bucket = "mountly-test"
      p.root = "pick"
      let account = Account(p, secret: "test-only")
      let index = try Storage(account)
      let store = try Storage(account)
      let pages = ExplorerPages()
      let indexing = model.beginOpening(index)
      let monitor = { [weak observer = model.sessionEvents] in observer }
      pages.open(store, in: model)
      defer {
        pages.close(store, in: model)
        model.endOpening(indexing)
      }
      guard monitor() != nil, monitor() === model.sessionEvents,
        model.openingSessions.count == 2
      else { throw Failure("Independent sessions did not share one observer") }
      await pages.load(pages.request, from: store)
      guard let first = pages.result?.items.first, first.directory, pages.result?.next != nil else {
        throw Failure(pages.error ?? "Expected a second page")
      }
      pages.next()
      let second = pages.request
      guard second.cursors.count == 2 else { throw Failure("Missing cursor") }
      await pages.load(second, from: store)
      guard pages.result?.items.isEmpty == false else { throw Failure("Empty second page") }
      let requests = store.transportHealth.requests
      let center = NSWorkspace.shared.notificationCenter
      func event(_ name: Notification.Name) async throws {
        let before = store.sessionGeneration
        center.post(name: name, object: nil)
        for _ in 0..<200 where store.sessionGeneration == before {
          try await Task.sleep(for: .milliseconds(5))
        }
        guard store.sessionGeneration != before, pages.request.session == nil,
          pages.request.cursors == [""], pages.error != nil, pages.result == nil
        else { throw Failure("Session change left an active page") }
      }
      try await event(NSWorkspace.willSleepNotification)
      guard index.sessionGeneration > 0 else { throw Failure("Opening disk missed sleep") }
      model.endOpening(indexing)
      let retired = index.sessionGeneration
      guard monitor() === model.sessionEvents, monitor() != nil else {
        throw Failure("Stopped watching while browsing")
      }
      try await event(NSWorkspace.didWakeNotification)
      pages.previous()
      pages.next()
      pages.enter(first.name)
      await pages.load(second, from: store)
      await pages.load(pages.request, from: store)
      guard store.transportHealth.requests == requests, index.sessionGeneration == retired,
        index.transportHealth.requests == 0, pages.request.path.isEmpty, pages.error != nil
      else { throw Failure("A stale page or an idle observer used the network") }

      pages.refresh(store)
      await pages.load(pages.request, from: store)
      let refreshed = store.transportHealth.requests
      pages.failed(Failure("Late response"), for: second)
      guard refreshed == requests + 1, pages.result?.items.first?.name == first.name,
        pages.error == nil, pages.request.cursors == [""]
      else { throw Failure("Refreshing did not start a new listing") }
      pages.enter(first.name)
      let selected = pages.request
      await pages.load(selected, from: store)
      guard pages.canChoose(selected, in: store) else {
        throw Failure("Fresh folder not selectable")
      }
      model.invalidateSessions()
      let beforeClose = store.transportHealth.requests
      guard !pages.canChoose(selected, in: store), pages.request.path == first.name else {
        throw Failure("Selectable stale folder")
      }
      pages.refresh(store)
      await pages.load(pages.request, from: store)
      guard !pages.canChoose(selected, in: store), pages.canChoose(pages.request, in: store),
        store.transportHealth.requests == beforeClose + 1
      else { throw Failure("Selection survived refresh") }
      pages.close(store, in: model)
      guard model.sessionEvents == nil, monitor() == nil, model.openingSessions.isEmpty,
        model.mounts.isEmpty, pages.result == nil
      else { throw Failure("Explorer retained a session") }
      print(
        "PASS opening and explorer sleep, wake, cursor, selection, explicit refresh, observer release"
      )
    }
  }
#endif
