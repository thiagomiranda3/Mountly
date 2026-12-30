#if DEBUG
  import Foundation
  import MountCore

  @MainActor enum ProfileListProbe {
    private static func refuses(_ label: String, _ action: () throws -> Void) throws {
      do { try action() } catch { return }
      throw Failure("Unexpected success: " + label)
    }

    private static func refusesAsync(_ label: String, _ action: () async throws -> Void)
      async throws
    {
      do { try await action() } catch { return }
      throw Failure("Unexpected success: " + label)
    }

    private enum Phase: String, CaseIterable { case prepared, saved, preferences }

    private static func fixture(_ id: UUID) -> (String, UserDefaults, URL) {
      let suite = "Mountly.Test.Profiles." + id.uuidString
      let folder = URL.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
      return (suite, UserDefaults(suiteName: suite)!, folder)
    }

    private static func stop(_ id: UUID, _ phase: Phase) throws {
      let (_, prefs, folder) = fixture(id)
      let list = ProfileList(defaults: prefs, folder: folder)
      guard list.summaries.count == 1, let original = list.summaries.first,
        original.id == id, original.kind == .demo
      else { throw Failure("Invalid profile fixture") }
      var changed = Profile()
      changed.id = id
      changed.kind = .demo
      changed.catalogRevision = UUID()
      changed.name = "After"
      let payload = try JSONEncoder().encode(changed)
      try list.replace([Summary(changed)]) {
        if phase == .prepared { Darwin._exit(77) }
        prefs.set(payload, forKey: id.uuidString)
        if phase == .preferences {
          guard let intent = try ConnectionRecord.read(in: folder)?.preparing else {
            throw Failure("Missing prepared update")
          }
          prefs.set(intent, forKey: "profiles")
        }
        guard prefs.synchronize() else { throw Failure("Cannot flush fixture preferences") }
        Darwin._exit(77)
      }
      throw Failure("Crash phase did not run")
    }

    private static func testStop(_ phase: Phase) async throws {
      let id = UUID()
      let (suite, prefs, folder) = fixture(id)
      let fm = FileManager.default
      try fm.createDirectory(
        at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer {
        prefs.removePersistentDomain(forName: suite)
        try? fm.removeItem(at: folder)
      }
      // A legacy record predates per-account revisions.
      var previous = Profile()
      previous.id = id
      previous.kind = .demo
      previous.name = "Before"
      prefs.set(try JSONEncoder().encode(previous), forKey: id.uuidString)
      let data = try JSONEncoder().encode([Summary(previous)])
      prefs.set(data, forKey: "profiles")
      guard prefs.synchronize(),
        ProfileList(defaults: prefs, folder: folder).summaries == [Summary(previous)],
        try ConnectionRecord.read(in: folder) == ConnectionRecord(current: data),
        let executable = Bundle.main.executableURL
      else { throw Failure("Legacy adoption failed") }
      let process = Process()
      process.executableURL = executable
      process.arguments = ["--smoke-test", "--profile-stop", id.uuidString, phase.rawValue]
      try process.run()
      for _ in 0..<250 where process.isRunning { try await Task.sleep(for: .milliseconds(40)) }
      if process.isRunning {
        process.terminate()
        throw Failure("Timed out running crash probe")
      }
      guard process.terminationStatus == 77, prefs.synchronize() else {
        throw Failure("Crash probe failed")
      }
      let interrupted = ProfileList(defaults: prefs, folder: folder)
      let review = try await interrupted.review()
      guard review.count == 1, review.first?.name == (phase == .prepared ? "Before" : "After")
      else { throw Failure("Unexpected credential revision at " + phase.rawValue) }
      let file = folder.appendingPathComponent("original.json")
      let destination = try await LocalCopyFolder.inspect(folder)
      let saved = try await interrupted.exportOriginal(to: file, in: destination)
      try await interrupted.restore(review, preserving: saved)
      let read = ProfileList(defaults: prefs, folder: folder)
      guard read.error == nil, read.summaries == review else {
        throw Failure("Restored index mismatch")
      }
      print(
        "PASS abrupt process exit " + phase.rawValue + ", released lock, recovered and reopened")
    }

    /// Only demo data passes through this gate. Use the real profile file
    /// and concurrent lookup while simulating a Keychain delay.
    @MainActor private struct Delayed<Value: Sendable> {
      let job: Task<Value, Error>
      let ready: AsyncStream<Void>
      let release: DispatchSemaphore

      init(_ operation: @escaping @MainActor @Sendable () async throws -> Value) {
        let gate = DispatchSemaphore(value: 0)
        let (events, notify) = AsyncStream<Void>.makeStream()
        release = gate
        ready = events
        job = Task {
          defer { notify.finish() }
          let pause: @Sendable () throws -> Void = {
            notify.yield()
            guard !Thread.isMainThread, gate.wait(timeout: .now() + 12) == .success else {
              throw Failure("Profile read stalled the main actor")
            }
          }
          return try await ProfileLookup.$reading.withValue(pause) { try await operation() }
        }
      }
      func wait() async throws {
        for await _ in ready { return }
        throw Failure("Lookup bypassed the profile reader")
      }
      func finish() {
        job.cancel()
        release.signal()
      }
    }

    private static func exerciseRecoveryPanel(
      _ model: Manager, destination: URL
    ) async throws {
      let panel = HeldFilePanel()
      defer { panel.finish(nil) }
      let alert = model.alert
      model.runProfileRecovery { list in
        _ = try await model.saveProfileOriginal(list, choosing: panel)
      }
      try await panel.waitUntilShown()
      guard let job = model.profileRecovery, model.busy,
        model.filePanels[model.profileList.recoveryPanelID] === panel
      else { throw Failure("The recovery panel was not reserved") }
      model.runProfileRecovery { _ in throw Failure("Duplicate recovery task") }
      guard model.profileRecovery == job else { throw Failure("Replaced the open request") }
      job.cancel()
      await job.value
      guard panel.cancelled, model.filePanels.isEmpty, model.profileRecovery == nil,
        !model.busy, model.alert == alert
      else { throw Failure("Canceling the recovery panel left work behind") }

      let pending = HeldFilePanel()
      defer { pending.finish(nil) }
      let list = model.profileList
      let waiting = Task { try await model.saveProfileOriginal(list, choosing: pending) }
      try await pending.waitUntilShown()
      try model.reloadProfiles()
      pending.finish(destination)
      try await refusesAsync("obsolete recovery panel") { _ = try await waiting.value }
      guard model.filePanels.isEmpty, !FileManager.default.fileExists(atPath: destination.path)
      else { throw Failure("Obsolete selection produced a file") }
      print(
        "PASS nonblocking recovery panel, duplicate action, cancellation and ignored late selection"
      )
    }

    private static func exerciseCancellation(_ model: Manager, _ summary: Summary) async throws {
      let id = summary.id
      let opening = Delayed { try await model.accountForUnmountedProfile(summary) }
      defer { opening.finish() }
      try await opening.wait()
      let mount = Delayed { try await model.mountFromShortcut(summary) }
      defer { mount.finish() }
      try await mount.wait()
      guard model.indexing.contains(id), model.mounts[id] == nil else {
        throw Failure("Connection was not reserved during lookup")
      }
      opening.release.signal()
      do {
        _ = try await opening.job.value
        throw Failure("Opened a stale editor after mounting began")
      } catch let error as Failure where error.message == L("Volume ocupado.") {}
      mount.job.cancel()
      let deadline = ContinuousClock.now + .seconds(3)
      while model.working[id] != L("Cancelando…"), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      guard model.working[id] == L("Cancelando…") else {
        model.cancelIndexing(id)
        throw Failure("Shortcut did not cancel the profile lookup")
      }
      mount.release.signal()
      do {
        try await mount.job.value
        throw Failure("Cancelled shortcut mounted a disk")
      } catch is CancellationError {}
      guard model.mounts[id] == nil, model.working[id] == nil, model.bridges[id] == nil,
        model.unconfirmed[id] == nil, !model.indexing.contains(id), model.issues[id] == nil
      else { throw Failure("Cancelled mount left a reservation") }
      print("PASS held editor, competing mount, shortcut cancellation and no disk")
    }

    static func exerciseReads(
      _ first: Manager, _ second: Manager, summary: Summary, update: Account
    ) async throws {
      try await exerciseCancellation(first, summary)
      let held = Delayed { try await first.accountForRead(summary) }
      let backup = Delayed { try await first.archive(includeNetworks: false) }
      defer {
        held.finish()
        backup.finish()
      }
      try await held.wait()
      try await backup.wait()
      guard try await second.accountForRead(summary).profile.catalogRevision == summary.revision
      else { throw Failure("Other account could not open") }
      let cancelled = Task {
        try await ProfileLookup.$reading.withValue({
          withUnsafeCurrentTask { $0?.cancel() }
        }) { try await second.accountForRead(summary) }
      }
      do {
        _ = try await cancelled.value
        throw Failure("Read ignored cancellation")
      } catch is CancellationError {}
      try second.save(update)
      backup.release.signal()
      do {
        _ = try await backup.job.value
        throw Failure("Created a backup with a superseded connection")
      } catch let failure as Failure where failure.message == first.profileIssue {}
      print("PASS refused stale backup after a second instance changed the connection")
      held.release.signal()
      do {
        _ = try await held.job.value
        throw Failure("Stale profile returned after another app changed it")
      } catch let failure as Failure where failure.message == first.profileIssue {}
      guard first.profileIssue != nil, second.profileIssue == nil,
        let updated = second.profiles.first,
        try await second.accountForRead(updated).profile.host == update.profile.host
      else { throw Failure("Failed to reopen the current account after a stale read") }
      print("PASS held account, independent open, cancellation and stale reader")
    }

    private static func exerciseRetarget(_ manager: Manager, _ editor: Account, _ update: Account)
      throws
    {
      let fm = FileManager.default
      let id = editor.profile.id
      let folder = EditSession.directory(id)
      guard !fm.fileExists(atPath: folder.path),
        Journal.root.deletingLastPathComponent().path == EditSession.root.path
      else { throw Failure("Expected isolated disk") }
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? fm.removeItem(at: folder) }
      let base = folder.appendingPathComponent("base.plist")
      let payload = Data("keep both copies".utf8)
      try payload.write(to: base)
      var equivalent = editor
      equivalent.profile.root = "Cafe\u{301}"
      guard equivalent.profile.root == editor.profile.root,
        !equivalent.profile.root.utf8.elementsEqual(editor.profile.root.utf8)
      else { throw Failure("Expected different bytes") }
      try refuses("byte-distinct root with saved disk") { try manager.save(equivalent) }
      let shadow = folder.appendingPathComponent("writes.shadow")
      try fm.moveItem(at: base, to: shadow)
      try refuses("orphan shadow retarget") { try manager.save(update) }
      try refuses("orphan shadow removal") { try manager.remove(id) }
      guard try Data(contentsOf: shadow) == payload else { throw Failure("Edited bytes changed") }
      try fm.removeItem(at: shadow)
      let records = Journal.root.appendingPathComponent(id.uuidString)
      try fm.createDirectory(at: records, withIntermediateDirectories: true)
      defer { try? fm.removeItem(at: records) }
      let pending = records.appendingPathComponent("pending")
      try payload.write(to: pending)
      try refuses("pending upload retarget") { try manager.save(update) }
      guard try Data(contentsOf: pending) == payload else { throw Failure("Pending bytes changed") }
      print("PASS retarget blocked for distinct Unicode bytes, orphaned shadow and pending upload")
    }

    static func run(_ model: Manager, capture: (Manager, String) throws -> Void) async throws {
      let args = CommandLine.arguments
      if let i = args.firstIndex(of: "--profile-stop"), i + 2 < args.count,
        let id = UUID(uuidString: args[i + 1]), let phase = Phase(rawValue: args[i + 2])
      {
        try stop(id, phase)
        return
      }
      for phase in Phase.allCases { try await testStop(phase) }

      let prefs = Manager.defaults
      let folder = Manager.profileFolder
      let root = folder.deletingLastPathComponent()
      let fm = FileManager.default
      guard CommandLine.arguments.contains("--smoke-test"), prefs !== UserDefaults.standard,
        model.profiles.isEmpty, prefs.object(forKey: "profiles") == nil,
        root.path == EditSession.root.path, root.lastPathComponent.hasPrefix("Mountly-"),
        !fm.fileExists(atPath: folder.path)
      else { throw Failure("Expected disposable profile suite") }
      var a = Profile()
      a.kind = .demo
      a.name = "Estúdio"
      a.host = "example.invalid"
      var b = Profile()
      b.kind = .demo
      b.name = "Pessoal"
      let key = a.id.uuidString
      let secondKey = b.id.uuidString
      defer {
        for name in ["profiles", key, secondKey] { prefs.removeObject(forKey: name) }
        try? fm.removeItem(at: root)
      }
      let encoder = JSONEncoder()
      func encode(_ rows: [Summary]) throws -> Data { try encoder.encode(rows) }
      let bad = Data("[{\"saved\":".utf8)
      var same = b
      same.name = a.name.uppercased()
      let row = Summary(a)
      var unknown = try JSONSerialization.jsonObject(with: encode([row])) as! [[String: Any]]
      unknown[0]["kind"] = "Not supported yet"
      var extended = try JSONSerialization.jsonObject(with: encode([row])) as! [[String: Any]]
      extended[0]["futureField"] = "must not become part of an automatic index"
      let malformed: [Data] = [
        try JSONSerialization.data(withJSONObject: extended),
        bad, Data(), try encode([row, row]), try encode([row, Summary(same)]),
        try JSONSerialization.data(withJSONObject: unknown),
      ]
      for data in malformed {
        prefs.set(data, forKey: "profiles")
        let broken = Manager()
        try refuses("write over unreadable preferences") { try broken.save(Account(b)) }
        guard (try? await broken.archive(includeNetworks: false)) == nil else {
          throw Failure("Exported an empty backup from damaged preferences")
        }
        try refuses("remove") { try broken.remove(a.id) }
        guard broken.profileIssue != nil, broken.profiles.isEmpty, broken.profileList.canExport,
          !broken.profileList.canReview, prefs.data(forKey: "profiles") == data,
          prefs.object(forKey: secondKey) == nil
        else { throw Failure("Unreadable list changed") }
        if data == bad { try capture(broken, "profile-protected") }
      }
      prefs.set("wrong type", forKey: "profiles")
      let wrong = Manager()
      try refuses("save with unknown format") { try wrong.save(Account(a)) }
      guard prefs.string(forKey: "profiles") == "wrong type" else {
        throw Failure("Type overwritten")
      }
      prefs.removeObject(forKey: "profiles")
      print("PASS malformed, duplicate ID or name, unsupported provider and wrong type stay intact")

      let second = Manager()
      a.root = "Café"
      try model.save(Account(a))
      guard let first = model.profiles.first, first.revision != nil,
        let expected = prefs.data(forKey: "profiles"), let saved = prefs.data(forKey: key)
      else { throw Failure("Missing revision") }
      try refuses("stale process") { try second.save(Account(b)) }
      try refuses("stale process deletion") { try second.remove(a.id) }
      try refuses("unknown ID") { try model.remove(b.id) }
      try second.reloadProfiles()
      let editor = try second.account(for: first)
      var update = editor
      update.profile.host = "updated.invalid"
      try exerciseRetarget(second, editor, update)
      try ConnectionRecord.locked(in: folder) {
        try refuses("second lock") { try second.save(update) }
      }
      guard prefs.data(forKey: "profiles") == expected, prefs.data(forKey: key) == saved,
        prefs.object(forKey: secondKey) == nil
      else { throw Failure("Concurrent modification") }
      try await exerciseReads(model, second, summary: first, update: update)
      try refuses("two editors for same name") { try second.save(editor) }
      try refuses("old account") { _ = try second.account(for: first) }
      try refuses("old removal") { try model.remove(a.id) }
      try refuses("old editor in current window") {
        try second.remove(a.id, expecting: editor.profile)
      }
      guard let current = second.profiles.first, current.revision != first.revision,
        let before = prefs.data(forKey: "profiles"), let actual = prefs.data(forKey: key),
        actual != saved
      else { throw Failure("Same-label edit lost") }
      try refuses("simulated keychain error") {
        try second.profileList.replace([current, Summary(b)]) { throw Failure("Denied") }
      }
      try second.checkProfileList()
      guard prefs.data(forKey: "profiles") == before,
        try ConnectionRecord.read(in: folder) == ConnectionRecord(current: before)
      else { throw Failure("Rollback failed") }
      print("PASS cross-instance overlap, held lock, stale editor, rollback and reload")

      var draft = try second.account(for: current).profile
      draft.catalogRevision = UUID()
      draft.name = "Arquivo"
      let next = Summary(draft)
      let after = try encode([next])
      let prepared = ConnectionRecord(current: before, preparing: after)
      try prepared.save(in: folder)
      let interrupted = Manager()
      guard interrupted.profileIssue != nil, interrupted.profileList.canReview,
        try await interrupted.profileList.review() == [current]
      else { throw Failure("Lost pre-commit") }
      try capture(interrupted, "profile-recovery")
      prefs.set(try encoder.encode(draft), forKey: key)
      let selected = try await interrupted.profileList.review()
      guard selected == [next] else { throw Failure("Lost post-commit") }
      let export = root.appendingPathComponent("list.json")
      try await exerciseRecoveryPanel(interrupted, destination: export)
      let destination = try await interrupted.validateCopyDestination(export, freeName: true)
      let damaged = try await interrupted.profileList.exportOriginal(to: export, in: destination)
      try await refusesAsync("overwrite existing export") {
        _ = try await interrupted.profileList.exportOriginal(to: export, in: destination)
      }
      try await refusesAsync("missing copy") {
        try await interrupted.restoreProfiles(selected, preserving: nil)
      }
      try await refusesAsync("old review") {
        try await interrupted.restoreProfiles([current], preserving: damaged)
      }
      try bad.write(to: export)
      try await refusesAsync("damaged original") {
        try await interrupted.restoreProfiles(selected, preserving: damaged)
      }
      try before.write(to: export)
      try await refusesAsync("rewritten with identical bytes") {
        try await interrupted.restoreProfiles(selected, preserving: damaged)
      }

      let secondExport = root.appendingPathComponent("saved.json")
      let savedCopy = try await interrupted.profileList.exportOriginal(
        to: secondExport, in: destination)
      let busy = Delayed {
        try await interrupted.restoreProfiles(selected, preserving: savedCopy)
      }
      defer { busy.finish() }
      try await busy.wait()
      interrupted.working[a.id] = "test"
      try refuses("reload while busy") { try interrupted.reloadProfiles() }
      try refuses("second writer during review") { try ConnectionRecord.locked(in: folder) {} }
      busy.release.signal()
      try await refusesAsync("became busy during final review") { try await busy.job.value }
      try await refusesAsync("restore while busy") {
        try await interrupted.restoreProfiles(selected, preserving: savedCopy)
      }
      interrupted.working[a.id] = nil
      let interruptedReview = Delayed {
        try await interrupted.restoreProfiles(selected, preserving: savedCopy)
      }
      defer { interruptedReview.finish() }
      try await interruptedReview.wait()
      interruptedReview.job.cancel()
      interruptedReview.release.signal()
      do {
        try await interruptedReview.job.value
        throw Failure("Canceled restoration committed preferences")
      } catch is CancellationError {}
      try ConnectionRecord.locked(in: folder) {}

      let replaced = Delayed {
        try await interrupted.restoreProfiles(selected, preserving: savedCopy)
      }
      defer { replaced.finish() }
      try await replaced.wait()
      try fm.moveItem(at: secondExport, to: root.appendingPathComponent("kept.json"))
      try before.write(to: secondExport, options: .withoutOverwriting)
      try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secondExport.path)
      replaced.release.signal()
      try await refusesAsync("replaced during review") { try await replaced.job.value }
      let validFile = root.appendingPathComponent("restored.json")
      let retained = try await interrupted.profileList.exportOriginal(
        to: validFile, in: destination)
      let reloaded = Delayed {
        try await interrupted.restoreProfiles(selected, preserving: retained)
      }
      defer { reloaded.finish() }
      try await reloaded.wait()
      try interrupted.reloadProfiles()
      reloaded.release.signal()
      try await refusesAsync("stale review after reload") { try await reloaded.job.value }
      // Another writer can acquire a different directory at the old
      // path. Identical record bytes do not transfer our reservation.
      let exchanged = Delayed {
        try await interrupted.restoreProfiles(selected, preserving: retained)
      }
      defer { exchanged.finish() }
      try await exchanged.wait()
      let moved = root.appendingPathComponent("held-index")
      try fm.moveItem(at: folder, to: moved)
      try ConnectionRecord.locked(in: folder) { try prepared.save(in: folder) }
      exchanged.release.signal()
      try await refusesAsync("index directory replaced during review") {
        try await exchanged.job.value
      }
      try ConnectionRecord.locked(in: moved) {}
      print("PASS rejected an identical index under another writer's reservation")
      print(
        "PASS recovery remained responsive, rejected replacement, reload, competing edit and cancellation"
      )
      guard prefs.data(forKey: "profiles") == before,
        try ConnectionRecord.read(in: folder) == prepared
      else {
        throw Failure("Original changed before confirmation")
      }
      try await interrupted.restoreProfiles(selected, preserving: retained)
      guard interrupted.profileIssue == nil, interrupted.profiles == [next],
        interrupted.mounts.isEmpty, !interrupted.busy, try Data(contentsOf: validFile) == before,
        try interrupted.account(for: next).profile == draft
      else { throw Failure("Restoration changed the account") }
      print(
        "PASS interruption before and after credential save, reviewed restoration and original verification"
      )

      let committed = try ConnectionRecord.read(in: folder)
      guard let original = committed?.current, committed?.preparing == nil else {
        throw Failure("Uncommitted list")
      }
      try ConnectionRecord(current: original, preparing: encode([next, Summary(b)])).save(
        in: folder)
      let add = Manager()
      guard try await add.profileList.review() == [next] else {
        throw Failure("Phantom connection")
      }
      prefs.set(try encoder.encode(b), forKey: secondKey)
      guard try await add.profileList.review() == [next, Summary(b)] else {
        throw Failure("Lost addition")
      }
      prefs.removeObject(forKey: secondKey)
      try ConnectionRecord(current: original, preparing: encode([])).save(in: folder)
      let deletion = Manager()
      guard try await deletion.profileList.review() == [next] else {
        throw Failure("Premature deletion")
      }
      prefs.removeObject(forKey: key)
      guard try await deletion.profileList.review().isEmpty else {
        throw Failure("Resurrected deletion")
      }
      try committed?.save(in: folder)
      prefs.set(bad, forKey: "profiles")
      let corrupt = Manager()
      try await refusesAsync("unexpected absent account") {
        _ = try await corrupt.profileList.review()
      }
      prefs.set(actual, forKey: key)
      try await refusesAsync("rolled back account") { _ = try await corrupt.profileList.review() }
      prefs.set(try encoder.encode(draft), forKey: key)
      guard try await corrupt.profileList.review() == [next] else {
        throw Failure("Missing reconstruction")
      }
      prefs.removeObject(forKey: "profiles")
      try await refusesAsync("preferences changed after review") {
        try await corrupt.restoreProfiles([next], preserving: retained)
      }
      let missing = Manager()
      try await missing.restoreProfiles([next], preserving: nil)
      try refuses("foreign write during keychain call") {
        try missing.profileList.replace([next, Summary(b)]) { prefs.set(bad, forKey: "profiles") }
      }
      guard prefs.data(forKey: "profiles") == bad else {
        throw Failure("Concurrent write overwritten")
      }
      let marker = folder.appendingPathComponent("Index.plist")
      try bad.write(to: marker)
      let poisoned = Manager()
      let final = root.appendingPathComponent("damaged.json")
      _ = try await poisoned.profileList.exportOriginal(to: final, in: destination)
      try await refusesAsync("damaged receipt") { _ = try await poisoned.profileList.review() }
      try refuses("damaged receipt overwritten") { try poisoned.save(Account(b)) }
      guard try Data(contentsOf: final) == bad, try Data(contentsOf: marker) == bad,
        prefs.data(forKey: "profiles") == bad
      else { throw Failure("Damaged evidence lost") }
      print(
        "PASS interrupted add/delete, missing credentials, external change, absent list and damaged receipt"
      )
    }
  }
#endif
