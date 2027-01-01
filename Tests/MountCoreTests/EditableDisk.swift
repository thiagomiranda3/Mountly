import Foundation
import Testing

@testable import MountCore

@Test func automaticUploadPolicy() throws {
  for path in [
    "", ".hidden", ".Trashes/file", "a/.git/config", "a/.DS_Store", "a/../b", "a//b", "x.tmp",
    "Partial.CRDOWNLOAD", "a/~$draft.docx", "draft.txt~", "Mountly-backup-1", "file.sb-AB",
    "download.part", "folder.download/part", "/root", "temp.lock", "Deck.key/index.zip",
    "Paper.PAGES/Data/media.jpeg", "Photos.photoslibrary/Private/item",
  ] {
    #expect(!DiskEvents.eligible(path))
  }
  #expect(DiskEvents.eligible("Pasta/ação final.txt"))
  var old = Profile()
  old.readOnly = false
  old.localEdits = true
  let encoded = try JSONEncoder().encode(old)
  #expect(!String(decoding: encoded, as: UTF8.self).contains("autoUpload"))
  #expect(try JSONDecoder().decode(Profile.self, from: encoded).autoUpload == nil)
  old.autoUpload = true
  let template = try ConnectionTemplate(old).encoded()
  #expect(!String(decoding: template, as: UTF8.self).contains("autoUpload"))
}

func verifyEditing(_ account: Account) async throws {
  var settings = account
  settings.profile.autoUpload = true
  settings.profile.root = settings.profile.root.appendingRemote(
    "Workspace-" + settings.profile.kind.rawValue)
  if settings.profile.kind.usesFTP { settings.profile.exclusiveFTPWriter = true }
  let remote = try Storage(settings)
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let disks = root.appendingPathComponent("disks")
  let logs = root.appendingPathComponent("pending")
  let temp = root.appendingPathComponent("other")
  for pass in 0...2 {
    var credentials = settings
    let requested = ProcessInfo.processInfo.environment["MOUNTLY_EXTENDED_DISK"]
    let capacity: EditCapacity = requested == "128" ? .extraLarge : .large
    let expanded = settings.profile.kind == .s3 && ["1", "64", "128"].contains(requested ?? "")
    if expanded {
      credentials.profile.editCapacity = pass == 0 ? capacity : .standard
    }
    if pass == 2 { credentials.secret = "invalid-offline-test" }
    let client = try Storage(credentials)
    let bridge = try await Bridge.editing(client, base: disks, journals: logs)
    let session = try #require(bridge.edits)
    let point: URL
    #if DEBUG
      if pass == 1, settings.profile.kind == .s3,
        ProcessInfo.processInfo.environment["MOUNTLY_EDIT_OUTCOME"] == "1"
      {
        point = try await Mount.$commandFault.withValue({ name, started in
          name == "diskutil image attach" && started ? EIO : nil
        }) { try await Mount.attach(bridge) }
        print("PASS editing image recovered using original URL, shadow and device")
      } else {
        point = try await Mount.attach(bridge)
      }
    #else
      point = try await Mount.attach(bridge)
    #endif
    if expanded {
      let size = try #require(
        try point.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity)
      #expect(abs(size - capacity.bytes) < 1 << 30)
      print("PASS expanded disk", pass, size)
    }
    var failed = false
    do {
      let values = try point.resourceValues(forKeys: [
        .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsEjectableKey,
      ])
      #expect(
        values.volumeIsLocal == true && values.volumeIsReadOnly == false
          && values.volumeIsEjectable == true)
      let largeURL = point.appendingPathComponent("partial.bin")
      let marker = Data("Mountly".utf8)
      let offset = (2 << 20) - 3
      let original = point.appendingPathComponent("original.txt")
      let untouched = point.appendingPathComponent("untouched.bin")
      let offline = point.appendingPathComponent("offline.txt")
      let nested = point.appendingPathComponent("Nested/ação.txt")
      let conflict = point.appendingPathComponent("changed.txt")
      let retained = point.appendingPathComponent("later.txt")
      let local = Data("local version".utf8)
      let external = Data("external changes".utf8)
      if pass == 0 {
        await #expect(throws: Failure.self) {
          try await Bridge.editing(client, base: disks, journals: logs)
        }
        let tagged = point.appendingPathComponent("Tagged.txt")
        try Data("Tagged".utf8).write(to: tagged)
        let before = try #require(try await session.review(only: "Tagged.txt").first)
        try AttributeFixture.attach(tagged)
        await #expect(throws: Failure.self) { try await session.publish(before) }
        await #expect(throws: Failure.self) { try await session.automaticChange("Tagged.txt") }
        let marked = try #require(try await session.review(only: "Tagged.txt").first)
        #expect(marked.metadata.contains([.tags, .resourceFork, .attributes]))
        try AttributeFixture.verify(tagged)
        let changedAttribute = Data([7, 42, 6])
        try #require(changedAttribute.withUnsafeBytes {
          setxattr(tagged.path, "org.mountly.example", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        } == 0)
        await #expect(throws: Failure.self) { try await session.publish(marked) }
        try fm.removeItem(at: tagged)
        let initial = try await session.review()
        print("Disk changes initial", initial.map(\.path))
        #expect(initial.isEmpty)
        let beforeEjection = await client.statistics().requests
        #expect(try await !session.hasLocalChanges())
        let immediate = point.appendingPathComponent("NotYetObserved.txt")
        let localEdit = Data("remain on this disk".utf8)
        try localEdit.write(to: immediate, options: .withoutOverwriting)
        #expect(try await session.hasLocalChanges())
        #expect(try Data(contentsOf: immediate) == localEdit)
        try fm.removeItem(at: immediate)
        #expect(try await !session.hasLocalChanges())
        #expect(await client.statistics().requests == beforeEjection)
        print(
          "PASS unattended ejection detected local edit without events or server traffic",
          settings.profile.kind)
        let (events, sink) = AsyncStream<Set<String>?>.makeStream()
        let watcher = try DiskEvents(point) { sink.yield($0?.writes) }
        try fm.createDirectory(
          at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Hello".utf8).write(to: nested, options: .atomic)
        let f = try FileHandle(forUpdating: original)
        try f.seek(toOffset: 2)
        try f.write(contentsOf: Data("XY".utf8))
        try f.synchronize()
        try f.close()
        try await Task.sleep(for: .milliseconds(950))
        withExtendedLifetime(watcher) { sink.finish() }
        var paths = Set<String>()
        for await batch in events {
          if let batch { paths.formUnion(batch) } else { Issue.record("Event gap") }
        }
        print("Disk events", paths)
        #expect(paths.contains("original.txt") && paths.contains("Nested/ação.txt"))
        #expect(try await session.automaticChange("original.txt") != nil)
        let automatic = try await session.automaticChange("Nested/ação.txt")
        #expect(automatic?.isNew == true)
        let changes = try await session.review()
        print("Disk changes edited", changes.map(\.path))
        #expect(Set(changes.map(\.path)) == Set(["original.txt", "Nested/ação.txt"]))
        for change in changes {
          try session.drafts.register([change.path])
          let key = try #require(session.drafts.paths[change.path])
          let witness = try await session.observeDraft(change.path, event: key)
          let event = try #require(try await session.automaticChange(change.path, observed: witness))
          try await session.publish(event)
          #expect(session.drafts.paths[change.path] == nil)
        }
        let history = try await session.recoveryCopies()
        try #require(history.count == 3)
        for stage in VolumeHealth.WritePhase.allCases {
          #expect(client.transportHealth.writes[stage]?.count == 2)
        }
        let savedPrior = try #require(history.first { !$0.local && $0.path == "original.txt" })
        #expect(try Data(contentsOf: savedPrior.url) == Data("abcdefgh".utf8))
        #expect(try MacMetadata.inspect(savedPrior.url).isEmpty)
        #expect(try await session.automaticChange("Nested/ação.txt") == nil)
        #expect(try await session.automaticChange("original.txt") == nil)
        let partial = try FileHandle(forUpdating: largeURL)
        try partial.seek(toOffset: UInt64(offset))
        try partial.write(contentsOf: marker)
        try partial.synchronize()
        try partial.close()
        let patch = try #require(try await session.review(only: "partial.bin").first)
        try await session.publish(patch)
        remote.refresh()
        let version = try await remote.stat("partial.bin")
        let check = try await remote.read(
          "partial.bin", entry: version, at: Int64(offset), count: marker.count)
        #expect(check == marker)
        // Simulate an independent replacement. On the next mount the shadow
        // still needs the *old* sectors surrounding our seven-byte patch.
        try external.write(to: temp)
        try await remote.apply(.put(temp, version), to: "partial.bin")
        let synced = try await session.review()
        #expect(synced.isEmpty)
        let estimate = try await session.offlinePlan()
        if !estimate.ready {
          #expect(estimate.count == 3 && estimate.bytes == (4 << 20) + 14)
          await #expect(throws: Failure.self) { try await session.review(compareContent: true) }
          let stop = DownloadControl()
          await #expect(throws: CancellationError.self) {
            try await session.prepareOffline(control: stop) { value, _ in
              if value == 14 { stop.cancel() }
            }
          }
          #expect(try await session.offlinePlan().count == 1)
        }
        try await session.prepareOffline(control: DownloadControl()) { _, _ in }
        #expect(try await session.offlinePlan().ready)
        try local.write(to: conflict, options: .atomic)
        let changed = try #require(try await session.automaticChange("changed.txt"))
        try external.write(to: temp)
        let old = try await remote.stat("changed.txt")
        try await remote.apply(.put(temp, old), to: "changed.txt")
        await #expect(throws: Failure.self) { try await session.publish(changed) }
        let journals = try fm.contentsOfDirectory(
          at: logs.appendingPathComponent(settings.profile.id.uuidString),
          includingPropertiesForKeys: nil)
        let pending = try PendingUpload(folder: #require(journals.first))
        #expect(pending.state == "conflict")
        #expect(try Data(contentsOf: pending.file) == local)
        try Data("pending".utf8).write(to: retained)
        if settings.profile.kind == .sftp {
          let cut = point.appendingPathComponent("cut.txt")
          let payload = Data("fixture-interrupt-upload".utf8) + Data(repeating: 88, count: 1 << 20)
          try payload.write(to: cut)
          let next = try #require(try await session.review(only: "cut.txt").first)
          await #expect(throws: Failure.self) { try await session.publish(next) }
          let staged = try fm.contentsOfDirectory(
            at: logs.appendingPathComponent(settings.profile.id.uuidString),
            includingPropertiesForKeys: nil
          ).map { try PendingUpload(folder: $0) }
          let interrupted = try #require(staged.first { $0.path == "cut.txt" })
          #expect(interrupted.state == "unconfirmed")
          let saved = try Data(contentsOf: interrupted.file)
          let intact = saved == payload
          #expect(intact)
          try fm.removeItem(at: cut)
        }
      } else if pass == 1 {
        let localLarge = try Data(contentsOf: largeURL)
        let preserved =
          localLarge.count == 4 << 20
          && localLarge.withUnsafeBytes { buf in
            let b = buf.bindMemory(to: UInt8.self)
            for i in b.indices {
              let expected =
                (offset..<(offset + marker.count)).contains(i)
                ? marker[i - offset] : UInt8(truncatingIfNeeded: i)
              if b[i] != expected { return false }
            }
            return true
          }
        #expect(preserved)
        #expect(try Data(contentsOf: retained) == Data("pending".utf8))
        #expect(try Data(contentsOf: conflict) == local)
        #expect(try Data(contentsOf: nested) == Data("Hello".utf8))
        let plan = try await session.review()
        #expect(Set(plan.map(\.path)) == Set(["changed.txt", "later.txt"]))
        let sending = try #require(plan.first { $0.path == "later.txt" })
        let witness = root.appendingPathComponent("original-pending.txt")
        try Data("pending".utf8).write(to: witness)
        let verified = try await session.bindForReview([sending], against: .file(witness))
        try await session.publish(#require(verified.first))
        let stale = try #require(try await session.review(only: "later.txt").first)
        try Data("changed after review".utf8).write(to: retained, options: .atomic)
        await #expect(throws: Failure.self) { try await session.publish(stale) }
        try fm.removeItem(at: retained)
        remote.refresh()
        #expect(try await remote.stat("later.txt").size == 7)
        let oldUntouched = try await remote.stat("untouched.bin")
        try external.write(to: temp)
        try await remote.apply(.put(temp, oldUntouched), to: "untouched.bin")
      } else {
        #expect(try await session.offlinePlan().ready)
        try await session.prepareOffline(control: DownloadControl()) { _, _ in
          Issue.record("Already prepared disk started another download")
        }
        let contents = try Data(contentsOf: untouched)
        let exact =
          contents.count == 4 << 20
          && contents.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            return b.indices.allSatisfy { b[$0] == UInt8(truncatingIfNeeded: $0) }
          }
        #expect(exact)
        #expect(try Data(contentsOf: offline) == Data("abcdefg".utf8))
        try await verifyUnchangedDraft(session, original: original, root: point)
        let stamp = try #require(
          try fm.attributesOfItem(atPath: offline.path)[.modificationDate] as? Date)
        try Data("offline".utf8).write(to: offline)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: offline.path)
        let fast = try await session.review()
        #expect(!fast.contains { $0.path == "offline.txt" })
        try session.drafts.register(["offline.txt"])
        let first = try #require(session.drafts.paths["offline.txt"])
        let superseded = try await session.observeDraft("offline.txt", event: first)
        try session.drafts.register(["offline.txt"])
        await #expect(throws: Failure.self) {
          try await session.automaticChange("offline.txt", observed: superseded)
        }
        let latest = try #require(session.drafts.paths["offline.txt"])
        let observed = try await session.observeDraft("offline.txt", event: latest)
        await #expect(throws: Failure.self) {
          try await session.automaticChange("original.txt", observed: observed)
        }
        let hinted = try await session.review()
        #expect(hinted.contains { $0.path == "offline.txt" })
        #expect(try await session.automaticChange("offline.txt")?.bytes == 7)
        let exactChanges = try await session.review(compareContent: true)
        #expect(Set(exactChanges.map(\.path)) == ["offline.txt", "changed.txt"])
        #expect(try Data(contentsOf: offline) == Data("offline".utf8))
        let reviewed = try #require(exactChanges.first { $0.path == "offline.txt" })
        let choices = try await session.review(only: "offline.txt", metadataOnly: true)
        let listed = try #require(choices.first)
        await #expect(throws: Failure.self) { try await session.publish(listed) }
        let bound = try await verifyReviewReference(
          session, changes: choices, disk: point, local: root)
        print("PASS independent original, tree, SHA-256 and list", settings.profile.kind)
        #expect(bound.reviewedContent == reviewed.reviewedContent)
        let mutation = try FileHandle(forWritingTo: offline)
        try mutation.write(contentsOf: Data("changed".utf8))
        try mutation.synchronize()
        try mutation.close()
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: offline.path)
        let damagedIdentity = try await session.info(offline)
        try #require(damagedIdentity.st_ino == observed.inode)
        try #require(EditSession.Stamp(damagedIdentity) == observed.stamp)
        // No second FSEvent. The restored timestamp and size are the same
        // as when the automatic queue first saw "offline".
        let silent = try #require(try await session.automaticChange("offline.txt", observed: observed))
        #expect(silent.reviewedContent == reviewed.reviewedContent)
        // The previous boot left a real conflict. Even after the UI has
        // admitted the event the actor must not stage a second automatic
        // upload with an unresolved journal for this profile.
        let stored = try Journal.pending(settings.profile.id, base: logs)
        let oldSession = client.sessionGeneration
        client.resetSession()
        do {
          try await session.publish(silent, session: oldSession)
          Issue.record("Used a replacement session for an old automatic edit")
        } catch let rejection as Failure { #expect(rejection.status == 502) }
        #expect(try Set(Journal.pending(settings.profile.id, base: logs)) == Set(stored))
        try #require(!stored.isEmpty)
        do {
          try await session.publish(silent)
          Issue.record("Published over an unresolved journal")
        } catch let rejection as Failure {
          #expect(rejection.status == 412)
          #expect(rejection.localizedDescription == L("Resolva as pendências antes de retomar."))
        }
        let remaining = try Journal.pending(settings.profile.id, base: logs)
        try #require(Set(remaining) == Set(stored))
        #expect(session.drafts.paths["offline.txt"] == latest)
        #expect(await client.statistics().requests == 0)
        // Preserve the fixtures outside the active queue and repeat the
        // original same-stamp test, this time exercising the staging path.
        try fm.moveItem(at: logs, to: root.appendingPathComponent("preserved-queue"))
        print(
          "PASS automatic preflight preserved unresolved journal and draft", settings.profile.kind)
        await #expect(throws: Failure.self) { try await session.publish(silent) }
        #expect(session.drafts.paths["offline.txt"] == latest)
        #expect(try Data(contentsOf: offline) == Data("changed".utf8))
        await #expect(throws: Failure.self) { try await session.publish(reviewed) }
        await #expect(throws: Failure.self) { try await session.publish(bound) }
        await #expect(throws: Failure.self) { try await session.bindForReview([bound]) }
        let invalid = try fm.contentsOfDirectory(
          at: logs.appendingPathComponent(settings.profile.id.uuidString),
          includingPropertiesForKeys: nil
        ).map { try PendingUpload(folder: $0) }.filter { $0.path == "offline.txt" }
        #expect(invalid.count == 3)
        for item in invalid { #expect(try Data(contentsOf: item.file) == Data("changed".utf8)) }
        print("PASS early event proof, replaced event and same-stamp unannounced edit", settings.profile.kind)
        #expect(invalid.allSatisfy { !$0.canRecover && $0.state == "receiving" })
        print("PASS same-size same-time post-review mutation blocked", settings.profile.kind)
        #expect(try Data(contentsOf: nested) == Data("Hello".utf8))
        let stats = await client.statistics()
        #expect(stats.requests == 0 && !stats.connected && stats.bytes == 0)
      }
      #expect(try Data(contentsOf: original) == Data("abXYefgh".utf8))
      remote.refresh()
      for (path, text) in [
        ("original.txt", "abXYefgh"), ("Nested/ação.txt", "Hello"),
        ("changed.txt", "external changes"),
      ] {
        let e = try await remote.stat(path)
        let data = try await remote.read(path, entry: e, at: 0, count: Int(e.size))
        #expect(data == Data(text.utf8))
      }
      if pass == 2 {
        let history = try await session.recoveryCopies()
        let manual = try #require(history.first { $0.local && $0.path == "later.txt" })
        let restored = root.appendingPathComponent("manual-after-delete")
        try await session.exportCopy(manual, to: restored)
        #expect(try Data(contentsOf: restored) == Data("pending".utf8))
        print("PASS manual revision after local deletion", settings.profile.kind)
        try fm.removeItem(at: nested)
        #expect(try await session.automaticChange("Nested/ação.txt") == nil)
        let saved = try #require(history.first { $0.path == "Nested/ação.txt" })
        let rescued = root.appendingPathComponent("rescued")
        try await session.exportCopy(saved, to: rescued)
        #expect(try Data(contentsOf: rescued) == Data("Hello".utf8))
        print("PASS retained automatic versions and local removal", settings.profile.kind)
        let snapshot = try #require(history.first {
          $0.local && $0.path == "original.txt"
        })
        let otherCopy = root.appendingPathComponent("offline-recovery")
        try await session.exportCopy(snapshot, to: otherCopy)
        #expect(try Data(contentsOf: otherCopy) == Data("abXYefgh".utf8))
        #expect(await client.statistics().requests == 0)
      }
      print("Editing test", settings.profile.kind, pass)
    } catch {
      print("Editing test failed", settings.profile.kind, pass, error)
      Issue.record(error)
      failed = true
    }
    try await Mount.ejectImage(point, owner: bridge)
    try await session.sealAfterEjection(point)
    bridge.finishUnmount()
    if failed { break }  // Later passes depend on the previous pass's exact contents.
  }
  try fm.removeItem(at: root)
}

func verifySelectiveOffline(_ source: Account) async throws {
  var profile = source
  profile.profile.root = "prefix/Selective"
  profile.profile.id = UUID()
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let selection: Set<String> = ["Pasta", "Pasta/Itens/dados.bin", "nota.txt"]
  for pass in 0...1 {
    if pass == 1 { profile.secret = "test-offline" }
    let storage = try Storage(profile)
    let bridge = try await Bridge.editing(
      storage, base: root, journals: root.appendingPathComponent("pending"))
    let session = try #require(bridge.edits)
    let point = try await Mount.attach(bridge)
    do {
      let start = await storage.statistics()
      if pass == 0 {
        let selected = try await session.offlinePlan(selection: selection)
        #expect(selected.count == 3 && selected.bytes == 16)
        await #expect(throws: Failure.self) { try await session.offlinePlan(selection: []) }
        await #expect(throws: Failure.self) { try await session.offlinePlan(selection: ["absent"]) }
        #expect(await storage.statistics().requests == start.requests)
        try await session.prepareOffline(selection: selection, control: DownloadControl()) { _, _ in
        }
      }
      #expect(try await session.offlinePlan(selection: selection).ready)
      #expect(try await session.offlinePlan().count == 1)
      #expect(try await session.offlinePlan(selection: ["Pasta2"]).bytes == 10)
      let before = await storage.statistics()
      let indicators = await session.savedOriginals([
        "Pasta/ação.txt", "Pasta/Itens/dados.bin", "nota.txt", "Pasta", "ausente",
      ])
      #expect(indicators == ["Pasta/ação.txt", "Pasta/Itens/dados.bin", "nota.txt"])
      #expect(await storage.statistics().requests == before.requests)
      for (name, text) in [
        ("Pasta/ação.txt", "saved"), ("Pasta/Itens/dados.bin", "nested"), ("nota.txt", "extra"),
      ] {
        #expect(try Data(contentsOf: point.appendingPathComponent(name)) == Data(text.utf8))
      }
      let after = await storage.statistics()
      #expect(before.requests == after.requests)
      if pass == 1 { #expect(after.requests == 0) }
      print(
        "PASS selective offline", pass, "remaining files", try await session.offlinePlan().count)
    } catch { Issue.record(error) }
    try await Mount.ejectImage(point, owner: bridge)
    try await session.sealAfterEjection(point)
    bridge.stop()
    rmdir(point.path)
  }
  let disk = root.appendingPathComponent(profile.profile.id.uuidString)
  let shadow = disk.appendingPathComponent("writes.shadow")
  let proof = disk.appendingPathComponent("mount-point.plist")
  let saved = try Data(contentsOf: proof)
  let bytes = try Data(contentsOf: shadow)
  try #require(!bytes.isEmpty)
  for truncate in [false, true] {
    var damaged = bytes
    if truncate { damaged.removeLast() } else { damaged[bytes.count / 2] ^= 1 }
    try damaged.write(to: shadow)
    let local = try Storage(profile)
    await #expect(throws: Failure.self) {
      try await Bridge.editing(local, base: root, journals: root.appendingPathComponent("pending"))
    }
    #expect(try Data(contentsOf: shadow) == damaged)
    #expect(try Data(contentsOf: proof) == saved)
    #expect(await local.statistics().requests == 0)
  }
  try bytes.write(to: shadow)
  do {
    let local = try Storage(profile)
    let restored = try await Bridge.editing(
      local, base: root, journals: root.appendingPathComponent("pending"))
    let session = try #require(restored.edits)
    #expect(!session.drafts.needsReview)
    // Interrupt between reserving the mount point and completing attachment.
    let empty = root.appendingPathComponent("empty")
    try await session.reserveMount(empty)
    try FileManager.default.removeItem(at: empty)
  }
  do {
    let local = try Storage(profile)
    let reopened = try await Bridge.editing(
      local, base: root, journals: root.appendingPathComponent("pending"))
    #expect(reopened.edits?.drafts.needsReview == true)
    #expect(await local.statistics().requests == 0)
  }
  print("PASS detached shadow corruption, truncation and interrupted attachment")
  // Simulate an external copy that dropped extended attributes but retained
  // every byte of the new disk index. Never treat it as a legacy disk.
  let index = root.appendingPathComponent(profile.profile.id.uuidString).appendingPathComponent(
    "base.plist")
  let contents = try Data(contentsOf: index)
  let stripped = root.appendingPathComponent("without-attributes")
  try contents.write(to: stripped)
  try #require(rename(stripped.path, index.path) == 0)
  let storage = try Storage(profile)
  await #expect(throws: Failure.self) {
    try await Bridge.editing(storage, base: root, journals: root.appendingPathComponent("pending"))
  }
  #expect(try Data(contentsOf: index) == contents)
  #expect(await storage.statistics().requests == 0)
  try FileManager.default.removeItem(at: root)
}

@Test func extendedDiskBudget() throws {
  try EditCapacity.standard.check(available: nil, originals: 0)
  for capacity in [EditCapacity.large, .extraLarge] {
    let required = Int64(capacity.bytes) * 2 + (64 << 20) + 123
    try capacity.check(available: required, originals: 123)
    for available in [nil, -1, 0, required - 1] as [Int64?] {
      #expect(throws: Failure.self) { try capacity.check(available: available, originals: 123) }
    }
    #expect(throws: Failure.self) { try capacity.check(available: 1, originals: .max) }
  }
  #expect(throws: DecodingError.self) {
    try JSONDecoder().decode(EditCapacity.self, from: Data("32768".utf8))
  }
}

// A previously published file may still match its earlier digest at the
// event. A later silent change must not disappear as an unchanged draft.
private func verifyUnchangedDraft(_ session: EditSession, original: URL, root: URL) async throws {
  let fm = FileManager.default
  let path = "original.txt"
  let saved = try Data(contentsOf: original)
  let modified = try #require(
    try fm.attributesOfItem(atPath: original.path)[.modificationDate] as? Date)
  try session.drafts.register([path])
  let event = try #require(session.drafts.paths[path])
  let proof = try await session.observeDraft(path, event: event)
  #expect(try await session.automaticChange(path, observed: proof) == nil)
  func replace(_ bytes: Data) throws {
    let writer = try FileHandle(forWritingTo: original)
    try writer.write(contentsOf: bytes)
    try writer.synchronize()
    try writer.close()
    try fm.setAttributes([.modificationDate: modified], ofItemAtPath: original.path)
  }
  var damaged = saved
  damaged[0] ^= 1
  try replace(damaged)
  let info = try await session.info(original)
  try #require(info.st_ino == proof.inode && EditSession.Stamp(info) == proof.stamp)
  await #expect(throws: Failure.self) {
    try await session.automaticChange(path, observed: proof)
  }
  #expect(session.drafts.paths[path] == event)
  try replace(saved)
  #expect(try await session.automaticChange(path, observed: proof) == nil)
  try session.drafts.confirmed(path, event: event)

  let scratch = "ephemeral.txt"
  let url = root.appendingPathComponent(scratch)
  try session.drafts.register([scratch])
  let first = try #require(session.drafts.paths[scratch])
  let absent = try await session.observeDraft(scratch, event: first)
  #expect(try await session.automaticChange(scratch, observed: absent) == nil)
  try Data().write(to: url, options: .withoutOverwriting)
  let empty = try await session.observeDraft(scratch, event: first)
  #expect(try await session.automaticChange(scratch, observed: empty) == nil)
  try saved.write(to: url)
  for observation in [empty, absent] {
    await #expect(throws: Failure.self) {
      try await session.automaticChange(scratch, observed: observation)
    }
  }
  try session.drafts.register([scratch])
  let last = try #require(session.drafts.paths[scratch])
  let current = try await session.observeDraft(scratch, event: last)
  #expect(try await session.automaticChange(scratch, observed: current)?.bytes == Int64(saved.count))
  try fm.removeItem(at: url)
  await #expect(throws: Failure.self) {
    try await session.automaticChange(scratch, observed: current)
  }
  try session.drafts.confirmed(scratch, event: last)
  print("PASS unchanged draft, missing, empty and deleted observations")
}
