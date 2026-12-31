import Foundation
import Synchronization
import Testing

@testable import MountCore

private func version(_ name: String, _ tag: String = "original", size: Int64 = 1) -> Entry {
  Entry(name: name, size: size, etag: "\"\(tag)\"")
}
private func folder(_ name: String) -> Entry { Entry(name: name, directory: true) }
private func receipt(_ entry: Entry) -> EditSession.Revision {
  EditSession.Revision(local: .init(bytes: 1, time: timespec()), remote: entry, content: Data())
}

@Test func offlineInboxRequiresAnExactChangedVersionInScope() async throws {
  let rows = ["Top": folder("Top"), "Top/a": version("a"), "Top/b": version("b")]
  func decision(
    _ listing: [Entry], selecting paths: Set<String> = ["Top/a"],
    kind: Provider = .dav, request: Bool = true
  ) async throws -> OfflinePreload? {
    let result = try await OfflineVersionReport.assess(
      originals: rows, receipts: ["Top/a": receipt(version("a", "latest"))], selection: paths,
      kind: kind, receiveChanges: request
    ) { path in
      if path.isEmpty { return [folder("Top")] }
      try #require(path == "Top")
      return listing
    }
    return result.incoming
  }
  let good = version("a", "next")
  let basic = try #require(try await decision([good, version("other")]))
  #expect(basic.items.map(\.path) == ["Top/a"] && basic.skip == nil)
  #expect(try await decision([good], request: false) == nil)
  #expect(try await decision([good], kind: .sftp) == nil)
  #expect(try await decision([version("a", "latest")])?.items.isEmpty == true)
  #expect(try await decision([version("a")], kind: .s3)?.items.count == 1)
  for listing in [
    [], [folder("a")], [version("A")], [version("a", "latest", size: 3)],
    [Entry(name: "a", size: 4)], [version("a", "next", size: 0)],
  ] {
    #expect(try await decision(listing)?.skip == .review)
  }
  for listing in [[good], [good, version("b"), version("extra")], [good, version("B")]] {
    #expect(try await decision(listing, selecting: ["Top"])?.skip == .review)
  }
}

@Test func offlineVersionsRequireReliableValidators() throws {
  let initial = version("first")
  let current = version("first", "other")
  let expiring = Entry(name: "first", size: 1, etag: "W/\"other\"")
  let empty = version("first", "")
  let plain = Entry(name: "first", size: 1)
  let unicode = version("first", "ação")
  let equivalent = version("first", "ação".decomposedStringWithCanonicalMapping)
  for kind in [Provider.dav, .s3] {
    #expect(OfflineVersionReport.difference(initial, initial, kind: kind) == nil)
    #expect(OfflineVersionReport.difference(initial, current, kind: kind) == .changed)
    #expect(OfflineVersionReport.difference(unicode, equivalent, kind: kind) == .changed)
    #expect(OfflineVersionReport.difference(plain, plain, kind: kind) == .uncertain)
    #expect(OfflineVersionReport.difference(initial, expiring, kind: kind) == .uncertain)
    #expect(OfflineVersionReport.difference(empty, empty, kind: kind) == .uncertain)
    #expect(OfflineVersionReport.difference(initial, folder("first"), kind: kind) == .changed)
    #expect(OfflineVersionReport.difference(initial, version("FIRST"), kind: kind) == .spelling)
  }
  for kind in [Provider.ftp, .sftp, .ftps, .implicitFTPS] {
    #expect(OfflineVersionReport.difference(initial, initial, kind: kind) == .uncertain)
    #expect(
      OfflineVersionReport.difference(initial, version("first", size: 11), kind: kind) == .changed)
    var earlier = plain
    var later = plain
    earlier.modified = Date(timeIntervalSince1970: 1000)
    later.modified = Date(timeIntervalSince1970: 1010)
    #expect(OfflineVersionReport.difference(earlier, later, kind: kind) == .changed)
  }
}

@Test func offlineVersionsScopeIncludesEmptyFoldersAndLatestReceipts() async throws {
  let original: [String: Entry] = [
    "A": folder("A"), "A/a": version("a"), "A/b": version("b"), "A/c": version("c"),
    "A/Empty": folder("Empty"), "A/Sub": folder("Sub"), "A/Sub/file": version("file"),
    "A/Move": folder("Move"), "A/Move/child": version("child"),
    "Other": folder("Other"), "Other/private": version("private"), "Note": version("Note"),
  ]
  let tree = [
    "": [folder("A"), folder("Other"), version("Note"), version("never shown")],
    "A": [
      version("a", "new"), version("b", "second"), folder("Empty"), folder("Sub"),
      folder("MOVE"), version("published"), folder("Created"),
    ],
    "A/Sub": [version("file")],
    "A/Empty": [version("first.txt")],
  ]
  let seen = Mutex<[String]>([])
  let summary = try await OfflineVersionReport.run(
    originals: original,
    receipts: [
      "A/b": receipt(version("b", "second")), "A/published": receipt(version("published")),
    ],
    selection: ["A", "A/Sub/file", "Note"], kind: .s3,
    list: { path in
      seen.withLock { $0.append(path) }
      return try #require(tree[path])
    })
  #expect(seen.withLock { $0.sorted() } == tree.keys.sorted())
  #expect(summary.folders == 4 && summary.matching == 4)
  #expect(summary.rows.map(\.path) == ["A/Created", "A/Empty/first.txt", "A/Move", "A/a", "A/c"])
  #expect(summary.counts == [.unlisted: 1, .added: 2, .changed: 1, .spelling: 1])
  #expect(summary.rows.first { $0.finding == .spelling }?.otherName == "MOVE")
}

@Test func offlineVersionsOneFileDoesNotScanUnselectedDirectories() async throws {
  let files: [String: Entry] = [
    "Top": folder("Top"), "Top/a": version("a"), "Top/sub": folder("sub"),
  ]
  let tree = [
    "": [folder("Top"), folder("unrelated")],
    "Top": [version("a"), folder("sub"), version("unselected")],
  ]
  let report = try await OfflineVersionReport.run(
    originals: files, receipts: [:], selection: ["Top/a"], kind: .sftp
  ) {
    try #require(tree[$0])
  }
  #expect(report.matching == 0 && report.folders == 2)
  #expect(report.rows.map(\.path) == ["Top/a"] && report.counts[.uncertain] == 1)
  let missing = try await OfflineVersionReport.run(
    originals: files, receipts: [:], selection: ["Top/a"], kind: .s3
  ) { _ in [] }
  #expect(missing.rows.map(\.path) == ["Top"] && missing.counts[.unlisted] == 1)
}

@Test func offlineVersionsRejectIncompleteAndCancelledReports() async throws {
  let files: [String: Entry] = ["Top": folder("Top"), "Top/a": version("a")]
  for selection in [Set<String>(), ["unknown"], ["Top", "absent"]] {
    await #expect(throws: Failure.self) {
      _ = try await OfflineVersionReport.run(
        originals: files, receipts: [:], selection: selection, kind: .dav
      ) { _ in
        Issue.record("Invalid selection reached network")
        return []
      }
    }
  }
  await #expect(throws: Failure.self) {
    _ = try await OfflineVersionReport.run(
      originals: files, receipts: [:], selection: ["Top"], kind: .dav
    ) { _ in
      [folder("Top"), folder("top")]
    }
  }
  await #expect(throws: Failure.self) {
    _ = try await OfflineVersionReport.run(
      originals: files, receipts: [:], selection: ["Top"], kind: .s3
    ) { path in
      if path == "Top" { throw Failure("Interrupted", 503) }
      return [folder("Top")]
    }
  }
  await #expect(throws: CancellationError.self) {
    _ = try await Task {
      try await OfflineVersionReport.run(
        originals: files, receipts: [:], selection: ["Top"], kind: .s3,
        list: { path in path.isEmpty ? [folder("Top")] : [] },
        progress: { _ in withUnsafeCurrentTask { $0?.cancel() } })
    }.value
  }
}

private func automaticMetadata(
  _ session: EditSession, storage: Storage, paths: Set<String>, manual: OfflineVersionReport
) async throws {
  let item = try await session.saveOfflineSelection(name: "Watch", paths: paths)
  let generation = storage.sessionGeneration
  let before = await storage.statistics()
  do {
    let busy = try #require(AuxiliaryRead(storage.profile))
    defer { withExtendedLifetime(busy) {} }
    let skipped = try await session.checkSavedVersions(item.reference, generation: generation)
    #expect(skipped == nil)
    #expect(await storage.statistics().requests == before.requests)
  }
  let check = try await session.checkSavedVersions(item.reference, generation: generation)
  let after = await storage.statistics()
  if storage.permitsOfflineCheck {
    let (opened, summary) = try #require(check)
    #expect(opened.id == item.id && summary.folders == manual.folders)
    #expect(
      summary.matching == manual.matching
        && summary.uncertain == manual.counts[.uncertain, default: 0])
    #expect(summary.differences + summary.uncertain == manual.rows.count)
    #expect(after.bytes == before.bytes && after.requests > before.requests)
    #expect(summary.preparation == nil)
    print(
      "PASS automatic metadata", storage.profile.kind.rawValue, summary.differences,
      summary.uncertain, after.requests - before.requests)
  } else {
    #expect(check == nil && after.requests == before.requests)
  }
  if storage.profile.kind.web, storage.permitsOfflineCheck, !manual.rows.isEmpty {
    let checked = try await session.checkSavedVersions(
      item.reference, generation: generation, download: .missingOriginals
    ) { _, _ in Issue.record("Scheduled a download despite unresolved differences") }
    #expect(checked?.summary.preparation == .review)
    #expect(await storage.statistics().bytes == after.bytes)
  }
  let finalRequests = await storage.statistics().requests
  try await session.removeOfflineSelection(item)
  if storage.permitsOfflineCheck {
    await #expect(throws: Failure.self) {
      _ = try await session.checkSavedVersions(item.reference, generation: generation)
    }
    #expect(await storage.statistics().requests == finalRequests)
  }
}

private func checkPreloadBoundaries(
  _ session: EditSession, storage: Storage, item: SavedOfflineSelection,
  paths: Set<String>
) async throws {
  guard storage.permitsOfflineCheck else { return }
  let generation = storage.sessionGeneration
  let baseline = try await session.offlinePlan(selection: paths)
  let before = await storage.statistics()
  try #require(baseline.count == 2 && baseline.bytes == 11)
  let temporary = try await session.saveOfflineSelection(name: "Temporary", paths: paths)
  await #expect(throws: Failure.self) {
    _ = try await session.checkSavedVersions(
      temporary.reference, generation: generation,
      download: .missingOriginals
    ) { _, _ in try await session.removeOfflineSelection(temporary) }
  }
  await #expect(throws: CancellationError.self) {
    _ = try await Task {
      try await session.checkSavedVersions(
        item.reference, generation: generation, download: .missingOriginals
      ) {
        _, _ in
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }.value
  }
  await #expect(throws: Failure.self) {
    _ = try await session.checkSavedVersions(
      item.reference, generation: generation, download: .missingOriginals
    ) { _, _ in storage.resetSession() }
  }
  let admitted = await storage.statistics()
  try #require(admitted.bytes == before.bytes)
  #expect(try await session.offlinePlan(selection: paths).count == baseline.count)
  let result = try await session.checkSavedVersions(
    item.reference, generation: storage.sessionGeneration, download: .missingOriginals)
  try #require(
    result?.summary.preparation == .prepared(files: baseline.count, bytes: baseline.bytes))
  let after = await storage.statistics()
  #expect(after.bytes - admitted.bytes == baseline.bytes)
  #expect(try await session.offlinePlan(selection: ["Elsewhere"]).count == 1)
  let again = try await session.checkSavedVersions(
    item.reference, generation: storage.sessionGeneration, download: .missingOriginals)
  #expect(again?.summary.preparation == .present)
  #expect(await storage.statistics().bytes == after.bytes)
  print(
    "PASS preload cancelled, removed and reset before GET, then two selected originals and no repeated GET"
  )
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_OFFLINE_VERSIONS"] == "1"))
func offlineVersionsMounted() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) })
  try #require(ports.count == fixtureProviders.count)
  for (kind, port) in zip(fixtureProviders, ports) {
    var p = Profile()
    p.id = UUID()
    p.kind = kind
    p.port = port
    p.host = "127.0.0.1"
    p.user = "fixture"
    p.name = "Offline-" + String(p.id.uuidString.prefix(8))
    p.root = "Offline-" + kind.rawValue
    p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
    p.allowPlain = true
    p.readOnly = false
    p.localEdits = true
    p.hideLocalDisk = true
    p.saveBattery = false
    if kind == .s3 { p.bucket = "mountly-test" }
    let base = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let records = base.appendingPathComponent("pending")
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    let account = Account(p, secret: "test-only")
    let storage = try Storage(account)
    let peer = try Storage(account)
    let bridge = try await Bridge.editing(storage, base: base, journals: records)
    let session = try #require(bridge.edits)
    let point = try await Mount.attach(bridge)
    #if DEBUG
      var verifyEjected: (@Sendable () async throws -> Void)?
    #endif
    var problem: Error?
    var incoming: OfflineInbox?
    do {
      let path = "Top/Note.txt"
      let quiet = await storage.statistics()
      let mine = try await session.saveOfflineSelection(name: "Top", paths: ["Top"])
      let mix = try await session.saveOfflineSelection(name: "Both", paths: ["Top", path])
      let library = try await session.savedOfflineSelections()
      try #require(library.unreadable == 0 && library.items.count == 2)
      let selected = try await session.openOfflineSelection(mine)
      try #require(selected == ["Top"])
      let withFile = try await session.openOfflineSelection(mix)
      let plan = try await session.offlinePlan(selection: selected)
      let overlap = try await session.offlinePlan(selection: withFile)
      #expect(
        withFile == ["Top", path] && overlap.count == plan.count && overlap.bytes == plan.bytes)
      try await session.removeOfflineSelection(mix)
      let noTraffic = await storage.statistics()
      #expect(noTraffic.requests == quiet.requests && noTraffic.bytes == quiet.bytes)
      let file = point.appendingPathComponent(path)
      let initial = Data("first".utf8)
      let pending = Data("draft".utf8)
      let remote = Data((kind == .s3 ? "other" : "longer").utf8)
      #if DEBUG
        if kind == .s3 {
          try await assertOfflinePreviewWithdrawal(session, profile: p.id, selected: selected)
        }
      #endif
      if kind == .s3 {
        try await checkPreloadBoundaries(session, storage: storage, item: mine, paths: selected)
      }
      try await session.prepareOffline(selection: selected, control: DownloadControl()) { _, _ in }
      let untouched = try await session.offlinePlan().count
      let beforeAudit = await storage.statistics()
      let prepared = try await session.offlinePlan(selection: selected)
      #if DEBUG
        if kind == .s3 {
          try await assertOfflineAuditWithdrawal(
            session, profile: p.id, selected: selected, plan: prepared)
        }
      #endif
      let verified = try await session.auditOffline(selection: selected, plan: prepared)
      #expect(verified.files > 0 && verified.files == prepared.storedCount)
      #expect(verified.bytes == prepared.storedBytes)
      let afterAudit = await storage.statistics()
      #expect(afterAudit.requests == beforeAudit.requests && afterAudit.bytes == beforeAudit.bytes)
      print(
        "PASS local offline audit", kind.rawValue, verified.files, verified.bytes, "requests",
        afterAudit.requests - beforeAudit.requests)
      #expect(try Data(contentsOf: file) == initial)
      let current = try await session.checkOfflineVersions(selection: selected)
      #expect(current.folders == 2 && current.matching + (current.counts[.uncertain] ?? 0) == 2)
      if kind == .s3 { #expect(current.matching == 2) }
      try pending.write(to: file)
      try await session.removeOfflineSelection(mine)
      #expect(try await session.savedOfflineSelections().items.isEmpty)
      #expect(try await session.offlinePlan(selection: selected).ready)
      #expect(try Data(contentsOf: file) == pending)
      print(
        "PASS saved offline selections without traffic, overlap, retained draft and originals",
        kind.rawValue)
      // A draft is not the common reference. Only the two prepared
      // originals inside the selection may contribute a proof.
      let start = await storage.statistics()
      let contents = try await session.checkOfflineContents(
        selection: selected, estimate: current.estimatedBytes)
      let compared = await storage.statistics()
      #expect(contents.matching == 2 && contents.compared == 2 && contents.rows.isEmpty)
      #expect(current.estimatedBytes == (kind == .s3 ? 11 : 22))
      #expect(compared.bytes - start.bytes == current.estimatedBytes)
      let absent = try await session.checkOfflineContents(
        selection: ["Elsewhere/Untouched"], estimate: 18)
      // Weak entries were saved at mount time. A versioned file
      // outside the prepared subset must not be fetched on demand.
      if untouched == 0 {
        #expect(absent.matching == 1 && absent.rows.isEmpty && absent.compared == 1)
        #expect(await storage.statistics().bytes - compared.bytes == absent.estimatedBytes)
      } else {
        #expect(untouched == 1 && absent.counts == [.notPrepared: 1] && absent.compared == 0)
        #expect(await storage.statistics().bytes == compared.bytes)
      }
      if kind == .s3 { #expect(untouched == 1) }
      #expect(try Data(contentsOf: file) == pending)
      // Keep the original folder warm, as it is on a mounted disk.
      let cached = try await storage.list("Top")
      #expect(cached.first { $0.name == "Note.txt" }?.size == 5)
      let second = base.appendingPathComponent("second-client")
      try remote.write(to: second)
      let previous = try await peer.stat(path)
      try await peer.apply(.put(second, previous), to: path)
      try await peer.apply(.put(second, nil), to: "Top/Added.txt")
      let before = await storage.statistics()
      let check = try await session.checkOfflineVersions(selection: selected)
      let after = await storage.statistics()
      #expect(check.rows.contains { $0.finding == .changed && $0.path == path })
      #expect(check.rows.contains { $0.finding == .added && $0.path == "Top/Added.txt" })
      #expect(check.folders == 2 && after.bytes == before.bytes && after.requests > before.requests)
      try await automaticMetadata(session, storage: storage, paths: selected, manual: check)
      #expect(try Data(contentsOf: file) == pending)
      let observed = try await session.checkOfflineContents(
        selection: selected, estimate: check.estimatedBytes)
      let additions = check.rows.filter { $0.finding == .added }.map(\.path)
      #expect(additions.count == (kind == .s3 ? 1 : 2))
      #expect(additions.allSatisfy { $0 == "Top/Added.txt" || $0.hasPrefix("Top/Mountly-backup-") })
      #expect(
        observed.matching == 1 && observed.counts == [.differentBytes: 1, .added: additions.count])
      #expect(observed.rows.filter { $0.finding == .added }.map(\.path) == additions)
      #expect(observed.rows.contains { $0.path == path && $0.finding == .differentBytes })
      #expect(await storage.statistics().bytes - after.bytes == check.estimatedBytes)

      if kind.web && storage.permitsOfflineCheck {
        incoming = try await checkIncoming(
          session, storage: storage, base: base,
          path: path, remote: remote, strong: previous.versioned && (kind == .s3 || untouched == 1))
        #expect(try Data(contentsOf: file) == pending)
        let fresh = try await session.offlinePlan(selection: selected)
        let audit = try await session.auditOffline(selection: selected, plan: fresh)
        #expect(audit.bytes == verified.bytes)
      }
      try await exportOfflineChanges(
        observed, storage: storage, folder: base, remote: remote, original: initial)
      #expect(try Data(contentsOf: file) == pending)
      let out = base.appending(path: "exported", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
      let folder = try await LocalCopyFolder.inspect(out)
      let changed = try #require(observed.rows.first { $0.path == path }?.serverCopy)
      let added = try #require(observed.rows.first { $0.path == "Top/Added.txt" }?.serverCopy)
      #expect(changed.compared == (kind == .s3))
      #expect(!added.compared)
      func export(_ version: OfflineServerCopy, _ name: String) async throws {
        let dest = out.appending(path: name)
        let approval = CopyApproval(
          dest, in: folder, from: storage, generation: storage.sessionGeneration)
        try await version.save(
          from: storage, to: dest, approval: approval, control: DownloadControl()
        ) { _, _ in }
      }
      for (server, name) in [(changed, "Server.txt"), (added, "New.txt")] {
        let start = await storage.statistics()
        try await export(server, name)
        let end = await storage.statistics()
        #expect(try Data(contentsOf: out.appending(path: name)) == remote)
        #expect(end.bytes - start.bytes == server.estimatedBytes)
        #expect(try Data(contentsOf: file) == pending)
      }
      let occupied = out.appending(path: "Keep.txt")
      try pending.write(to: occupied, options: .withoutOverwriting)
      let traffic = await storage.statistics()
      await #expect(throws: Failure.self) { try await export(changed, "Keep.txt") }
      #expect(await storage.statistics().requests == traffic.requests)
      #expect(try Data(contentsOf: occupied) == pending)
      await #expect(throws: Failure.self) {
        _ = try await session.checkOfflineContents(
          selection: selected, estimate: check.estimatedBytes
        ) { _ in
          storage.resetSession()
        }
      }
      let retired = await storage.statistics()
      let old = try #require(observed.batch)
      let stale = out.appending(path: "Too-late")
      let rejected = CopyApproval(
        stale, in: folder, from: storage, generation: storage.sessionGeneration)
      await #expect(throws: Failure.self) {
        try await old.save(
          from: storage, to: stale, approval: rejected, control: DownloadControl()
        ) { _, _ in }
      }
      await #expect(throws: Failure.self) { try await export(changed, "Retired.txt") }
      #expect(await storage.statistics().requests == retired.requests)
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
          == ["Keep.txt", "New.txt", "Server.txt"])
      #expect(try Data(contentsOf: file) == pending)
      print(
        "PASS server export, exact budget, collision, stale report and independent draft",
        kind.rawValue)
      #expect(try await session.offlinePlan().count == untouched)
      #expect(try await session.offlinePlan(selection: selected).ready)
      #expect(try Journal.pending(p.id, base: records).isEmpty)
      await #expect(throws: Failure.self) {
        _ = try await session.checkOfflineVersions(selection: selected) { _ in
          storage.resetSession()
        }
      }
      #expect(try Data(contentsOf: file) == pending)
      print(
        "PASS offline metadata, verified selection, missing original, second client, retained draft, reset",
        kind.rawValue,
        "requests", after.requests - before.requests)
      #if DEBUG
        if kind == .s3 {
          verifyEjected = try await queueOfflineChangesBeforeEject(session, profile: p.id)
        }
      #endif
    } catch { problem = error }
    try await Mount.ejectImage(point, owner: bridge)
    try await session.sealAfterEjection(point)
    bridge.finishUnmount()
    if let problem { throw problem }
    #if DEBUG
      try await verifyEjected?()
    #endif
    if let incoming {
      try await saveReceivedAfterEject(
        incoming, storage: storage, base: base,
        expected: Data((kind == .s3 ? "other" : "longer").utf8))
    }
    try FileManager.default.removeItem(at: base)
  }
}

private func checkIncoming(
  _ session: EditSession, storage: Storage, base: URL, path: String, remote: Data, strong: Bool
) async throws -> OfflineInbox? {
  let start = await storage.statistics()
  let generation = storage.sessionGeneration
  let broad = try await session.saveOfflineSelection(name: "Changed folder", paths: ["Top"])
  let blocked = try await session.checkSavedVersions(
    broad.reference, generation: generation, download: .incoming
  ) { _, _ in Issue.record("Unexpected download after an unrelated addition") }
  #expect(blocked?.summary.preparation == .review)
  try await session.removeOfflineSelection(broad)
  let list = try await session.saveOfflineSelection(name: "One change", paths: [path])
  let got = try await session.checkSavedVersions(
    list.reference, generation: generation, download: .incoming
  ) { count, bytes in
    #expect(count == 1 && bytes == 2 * remote.count)
  }
  if got?.summary.preparation == .review && !strong {
    #expect(await storage.statistics().bytes == start.bytes)
    try await session.removeOfflineSelection(list)
    return nil
  }
  try #require(got?.summary.preparation == .received(files: 1, bytes: Int64(remote.count)))
  let second = try await session.checkSavedVersions(
    list.reference, generation: generation, download: .incoming
  ) { _, _ in Issue.record("Replaced a waiting batch") }
  #expect(second?.summary.preparation == .waitingForReview)
  let end = await storage.statistics()
  #expect(end.bytes - start.bytes == 2 * remote.count)
  try await session.removeOfflineSelection(list)
  let box = try #require(try await OfflineInbox.read(storage.profile, in: base))
  #expect(box.paths == [path])
  return box
}

private func saveReceivedAfterEject(
  _ previous: OfflineInbox, storage: Storage, base: URL, expected: Data
) async throws {
  let before = await storage.statistics()
  let box = try #require(try await OfflineInbox.read(storage.profile, in: base))
  #expect(box.id == previous.id)
  let outside = URL.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: outside) }
  let parent = try await LocalCopyFolder.inspect(outside)
  let folder = outside.appending(path: "Received")
  try await box.save(to: folder, in: parent, control: DownloadControl()) { _, _ in }
  #expect(try Data(contentsOf: folder.appending(path: "Top/Note.txt")) == expected)
  #expect(await storage.statistics().requests == before.requests)
  print(
    "PASS incoming versions", storage.profile.kind.rawValue,
    "two matching GETs, existing draft, exact selection and disconnected export without traffic")
}
