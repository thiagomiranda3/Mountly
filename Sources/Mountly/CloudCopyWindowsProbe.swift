#if DEBUG
  import AppKit
  import MountCore

  /// Exercise two real panels off screen. No permission, mount or browser is required.
  @MainActor enum CloudCopyWindowsProbe {
    private static func select(_ url: URL, in panel: CloudCopyWindow) throws {
      switch panel {
      case let dropbox as DropboxCopyWindow: dropbox.preview(url)
      case let drive as GoogleDriveCopyWindow: drive.preview(url)
      case let one as OneDriveCopyWindow: one.preview(url)
      default: throw Failure("Unexpected copy window")
      }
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
      let volume = root.appending(path: "mounted", directoryHint: .isDirectory)
      let windows = model.copyWindows
      var builds = 0
      func resolve(_ account: Account, _ id: UUID) throws -> CloudCopyWindow {
        let summary = Summary(account.profile)
        return try windows.resolve(summary, mount: id) {
          builds += 1
          return service.makeWindow(model, for: summary) { account }
        }
      }
      model.previewCopyMount(a.profile.id, at: volume)
      defer { model.previewCopyMount(a.profile.id, at: nil) }
      guard let one = model.mountInstances[a.profile.id] else {
        throw Failure("Missing test mount")
      }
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
      try await exerciseDrop(left, source: first, other: second, volume: volume)
      try select(first, in: left)
      try select(second, in: right)
      guard left.working, right.working, model.busy, !model.canReloadProfiles else {
        throw Failure("Missing simultaneous copy work")
      }
      let check = EjectionCheck(model, id: a.profile.id, url: volume)
      var blocked = false
      do { try check.requireIdle() } catch is Failure { blocked = true }
      guard blocked else { throw Failure("Ejection admitted during a cloud copy") }
      try EjectionCheck(model, id: UUID(), url: volume).requireIdle()
      for _ in 0..<1000 where windows.working { try await Task.sleep(for: .milliseconds(10)) }
      guard !windows.working, left.selection?.name == "A.txt", right.selection?.name == "B.txt"
      else {
        throw Failure("Selections crossed")
      }
      try check.requireIdle()
      var staleWork = false
      left.run("Awaiting transfer") { _ in staleWork = true }
      try select(second, in: right)
      model.invalidateSessions()
      guard left.stopping, !right.stopping else {
        throw Failure("Session change kept a remote job or cancelled a local selection")
      }
      for _ in 0..<1000 where windows.working { try await Task.sleep(for: .milliseconds(10)) }
      guard !staleWork, !windows.working, left.selection?.name == "A.txt",
        right.selection?.name == "B.txt", !left.issue.isEmpty
      else { throw Failure("Session change lost a selection or replayed work") }
      try select(second, in: right)
      var started = false
      model.working[a.profile.id] = check.phase
      left.run("Busy") { _ in started = true }
      model.working[a.profile.id] = nil
      guard !left.working else { throw Failure("Started after ejection began") }
      left.run("Waiting") { _ in started = true }
      guard left.working else { throw Failure("Missing queued work") }
      windows.mountEnded(a.profile.id, mount: two)
      windows.mountEnded(b.profile.id, mount: one)
      guard !left.detached, !right.detached else { throw Failure("Wrong volume was cancelled") }
      model.previewCopyMount(a.profile.id, at: nil)
      guard left.detached, left.stopping, !right.detached, right.working else {
        throw Failure("Ejection did not target the old window")
      }
      for _ in 0..<1000 where left.working { try await Task.sleep(for: .milliseconds(10)) }
      left.run("Late") { _ in started = true }
      guard !started, !left.working, left.selection == nil, left.windowShouldClose(left.window)
      else { throw Failure("Queued work survived ejection") }
      try select(second, in: right)
      left.window.close()
      guard left.closed, left.selection?.name == nil, right.working, model.busy,
        !model.canReloadProfiles,
        windows.frontmost(in: []) === right
      else { throw Failure("Closing one window detached both") }
      model.previewCopyMount(a.profile.id, at: volume)
      guard let next = model.mountInstances[a.profile.id], next != one else {
        throw Failure("Reused previous mount")
      }
      let reopened = try resolve(a, next)
      defer { reopened.window.close() }
      windows.release(left)
      windows.mountEnded(a.profile.id, mount: one)
      guard !reopened.detached, try resolve(a, next) === reopened, builds == 3,
        reopened.selection?.name == nil
      else {
        throw Failure("Late release removed a newer panel")
      }
      for _ in 0..<1000 where windows.working { try await Task.sleep(for: .milliseconds(10)) }
      guard !windows.working, right.selection?.name == "B.txt" else {
        throw Failure("Second lost source")
      }
      windows.mountEnded(b.profile.id, mount: two)
      guard right.detached, right.selection == nil, !reopened.detached else {
        throw Failure("Kept an idle selection after ejection")
      }
      print("PASS ejection guards, queued cancellation, same path remount and late notifications")
      print("PASS two simultaneous copy panels, independent selections, stale mount and late close")
    }
  }
#endif
