#if DEBUG
  import AppKit
  import MountCore

  /// Exercise two real panels off screen. No permission, mount or browser is required.
  @MainActor enum CloudCopyWindowsProbe {
    private static func select(_ url: URL, in panel: any CloudCopyPresenting) throws {
      switch panel {
      case let dropbox as DropboxCopyWindow: dropbox.preview(url)
      case let drive as GoogleDriveCopyWindow: drive.preview(url)
      case let one as OneDriveCopyWindow: one.preview(url)
      default: throw Failure("Unexpected copy window")
      }
    }

    private static func selected(_ panel: any CloudCopyPresenting) -> String? {
      if let dropbox = panel as? DropboxCopyWindow { return dropbox.selection?.name }
      return (panel as? CloudCopyWindow)?.selection?.name
    }

    static func exercise(_ model: Manager, service: CloudCopySource.Service, in root: URL)
      async throws
    {
      func account(_ label: String) throws -> Account {
        var profile = Profile()
        profile.name = label
        switch service {
        case .oneDrive: profile.kind = .onedrive
        case .googleDrive: profile.kind = .drive
        case .dropbox: profile.kind = .dropbox
        }
        let draft = Account(profile)
        return try CloudApproval.preview(
          for: draft, base: root.appendingPathComponent("session-" + label)
        ).confirming(draft)
      }
      let a = try account("Volume A")
      let b = try account("Volume B")
      let first = root.appendingPathComponent("A.txt")
      let second = root.appendingPathComponent("B.txt")
      try Data("first".utf8).write(to: first, options: .withoutOverwriting)
      try Data("second".utf8).write(to: second, options: .withoutOverwriting)
      let windows = model.copyWindows
      var builds = 0
      func resolve(_ account: Account, _ id: UUID) throws -> any CloudCopyPresenting {
        let summary = Summary(account.profile)
        return try windows.resolve(summary, mount: id) {
          builds += 1
          return service.makeWindow(model, for: summary) { account }
        }
      }
      let one = UUID()
      let two = UUID()
      let left = try resolve(a, one)
      defer { if !left.closed { left.window.close() } }
      let right = try resolve(b, two)
      defer { if !right.closed { right.window.close() } }
      guard left !== right, try resolve(a, one) === left, try resolve(b, two) === right,
        left.window.title.contains(a.profile.name), right.window.title.contains(b.profile.name),
        windows.frontmost(in: [left.window, right.window]) === left,
        windows.frontmost(in: [right.window, left.window]) === right
      else { throw Failure("Crossed profiles or focused the wrong window") }
      var revised = a
      revised.profile.catalogRevision = UUID()
      for (stale, instance) in [(revised, one), (a, UUID())] {
        var rejected = false
        do { _ = try resolve(stale, instance) } catch { rejected = true }
        guard rejected, builds == 2 else { throw Failure("Reused a stale copy window") }
      }
      try select(first, in: left)
      try select(second, in: right)
      guard left.working, right.working, model.busy, !model.canReloadProfiles else {
        throw Failure("Missing simultaneous copy work")
      }
      for _ in 0..<1000 where windows.working { try await Task.sleep(for: .milliseconds(10)) }
      guard !windows.working, selected(left) == "A.txt", selected(right) == "B.txt" else {
        throw Failure("Selections crossed")
      }
      try select(second, in: right)
      left.window.close()
      guard left.closed, selected(left) == nil, right.working, model.busy, !model.canReloadProfiles,
        windows.frontmost(in: []) === right
      else { throw Failure("Closing one window detached both") }
      let next = UUID()
      let reopened = try resolve(a, next)
      defer { reopened.window.close() }
      windows.release(left)
      guard try resolve(a, next) === reopened, builds == 3, selected(reopened) == nil else {
        throw Failure("Late release removed a newer panel")
      }
      for _ in 0..<1000 where windows.working { try await Task.sleep(for: .milliseconds(10)) }
      guard !windows.working, selected(right) == "B.txt" else {
        throw Failure("Second lost source")
      }
      print("PASS two simultaneous copy panels, independent selections, stale mount and late close")
    }
  }
#endif
