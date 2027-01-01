import Foundation
import Testing

@testable import MountCore

@Test func writeValidators() throws {
  let raw = Entry(name: "doc", directory: false, etag: "123-abc")
  #expect(!raw.versioned)
  #expect(try raw.writeValidator(.dav) == "\"123-abc\"")
  #expect(throws: Failure.self) { try raw.writeValidator(.s3) }
  for value in ["", "*", "W/\"old\"", "\"old\", \"new\"", "\"old\n\""] {
    let entry = Entry(name: "doc", directory: false, etag: value)
    #expect(!entry.versioned)
    #expect(throws: Failure.self) { try entry.writeValidator(.dav) }
  }
}

@Test func incompleteInventories() throws {
  let base = "https://example.invalid/disk/"
  let valid =
    "<response><href>/disk/file</href><propstat><prop><getcontentlength>10</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat></response>"
  func list(_ item: String) throws -> [Entry] {
    try Listing.dav(Data(("<multistatus>" + item + "</multistatus>").utf8), base: base)
  }
  #expect(try list(valid).count == 1)
  #expect(throws: Failure.self) { try list("") }
  #expect(throws: Failure.self) {
    try list(
      valid
        + "<response><href>/disk/hidden</href><status>HTTP/1.1 403 Forbidden</status></response>")
  }
  #expect(throws: Failure.self) {
    try list(valid.replacingOccurrences(of: "200 OK", with: "403 Forbidden"))
  }
  #expect(throws: Failure.self) {
    try list(valid.replacingOccurrences(of: "/disk/file", with: "/other/file"))
  }
  #expect(throws: Failure.self) {
    try Listing.s3(
      Data("<ListBucketResult><Contents><Key>unknown</Key></Contents></ListBucketResult>".utf8),
      prefix: "")
  }
}

@Test func persistentDrafts() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let q = try DraftQueue(root)
  try q.register(["a", "b"])
  let snapshot = q.review
  try q.register(["a"])
  try q.confirmed("a", event: snapshot.paths["a"])
  try q.confirmed("b", event: snapshot.paths["b"])
  try q.register(nil)
  let reopened = try DraftQueue(root)
  #expect(reopened.paths.count == 1)
  #expect(reopened.paths["a"] != snapshot.paths["a"])
  #expect(reopened.needsReview)
  try reopened.clearReviewed(snapshot)
  #expect(reopened.needsReview)
  try reopened.clearReviewed(reopened.review)
  #expect(try DraftQueue(root).paths.isEmpty)
}

@Test func recoveryStorageBudget() throws {
  #expect(throws: Failure.self) {
    try EditSession.requireFreeSpace(64 << 20, incoming: 1, backup: 0)
  }
  #expect(throws: Failure.self) {
    try EditSession.requireFreeSpace(Int64.max, incoming: Int64.max, backup: 1)
  }
  #expect(throws: Failure.self) {
    try EditSession.requireFreeSpace(72 << 20, incoming: 4 << 20, backup: 5 << 20)
  }
  try EditSession.requireFreeSpace(72 << 20, incoming: 4 << 20, backup: 4 << 20)
}

@Test func compareVersions() {
  let x = Data([1])
  let y = Data([2])
  let z = Data([3])
  #expect(EditSession.classify(base: x, mac: x, server: x) == nil)
  #expect(EditSession.classify(base: x, mac: y, server: z) == .conflict)
  #expect(EditSession.classify(base: x, mac: x, server: z) == .receive)
  #expect(EditSession.classify(base: x, mac: y, server: x) == .send)
  #expect(EditSession.classify(base: x, mac: y, server: y) == .identical)
  #expect(EditSession.classify(base: nil, mac: x, server: y) == .conflict)
  #expect(EditSession.classify(base: nil, mac: x, server: nil) == .send)
  #expect(EditSession.classify(base: nil, mac: nil, server: x) == .receive)
  #expect(EditSession.classify(base: x, mac: nil, server: y) == .localMissing)
  #expect(EditSession.classify(base: x, mac: y, server: nil) == .remoteMissing)
}

func verifyReconciliation(_ account: Account) async throws {
  var settings = account
  settings.profile.id = UUID()
  settings.profile.root = settings.profile.root.appendingRemote(
    "Sync-" + settings.profile.kind.rawValue)
  if settings.profile.kind.usesFTP { settings.profile.exclusiveFTPWriter = true }
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let server = try Storage(settings)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  let temp = root.appendingPathComponent("other")
  func put(_ path: String, _ bytes: Data, new: Bool = false) async throws {
    try bytes.write(to: temp)
    server.refresh()
    let previous = new ? nil : try await server.stat(path)
    try await server.apply(.put(temp, previous), to: path)
  }
  let external = Data("external".utf8)
  let mine = Data("my draft".utf8)
  if settings.profile.kind.usesRename {
    let stress = Int(ProcessInfo.processInfo.environment["MOUNTLY_CLAIM_STRESS"] ?? "") ?? 1
    for _ in 0..<min(max(1, stress), 100) {
      await #expect(throws: CancellationError.self) {
        _ = try await Bridge.editing(
          Storage(settings), base: root, journals: root.appendingPathComponent("Journal"),
          approve: { _, _ in false })
      }
    }
    let snapshot = root.appendingPathComponent(settings.profile.id.uuidString)
      .appendingPathComponent("base.plist")
    #expect(!fm.fileExists(atPath: snapshot.path))
  }
  for pass in 0...1 {
    let client = try Storage(settings)
    let bridge = try await Bridge.editing(
      client, base: root, journals: root.appendingPathComponent("Journal"))
    let edits = try #require(bridge.edits)
    let point = try await Mount.attach(bridge)
    func url(_ path: String) -> URL { point.appendingPathComponent(path) }
    do {
      if pass == 0 {
        if settings.profile.kind == .sftp { try await verifyIncomingOnEditDisk(point) }
        let raw = try FileHandle(forUpdating: url("sectors.bin"))
        try raw.seek(toOffset: (2 << 20) - 3)
        try raw.write(contentsOf: Data("Mountly".utf8))
        try raw.synchronize()
        try raw.close()
        if try await edits.offlinePlan().ready == false {
          await #expect(throws: Failure.self) { try await edits.compareServer() }
          try await edits.prepareOffline(control: DownloadControl()) { _, _ in }
        }
        try await verifyUnprepared(settings, root: root) {
          try await put("sectors.bin", Data(repeating: 88, count: 4 << 20))
        }
        try await put("pull.txt", Data("new size on server".utf8))
        try await put("apply.txt", external)
        try await put("dual.txt", external)
        try await put("keep.txt", external)
        try await put("same.txt", mine)
        try await put("new.txt", mine, new: true)
        try await server.apply(.mkdir, to: "RemoteFolder")
        try await put("RemoteFolder/ação.txt", mine, new: true)
        if settings.profile.kind == .s3, let alternate = ProcessInfo.processInfo.environment["MOUNTLY_S3_SERVER"],
          !alternate.isEmpty
        {
          // rclone serve s3 does not maintain versions. First verify the
          // client refuses deletion. Then simulate an independent peer
          // removing this test object from the disposable loopback server.
          try #require(settings.profile.host == "127.0.0.1" && settings.profile.bucket == "mountly-test")
          try #require(settings.profile.root == "prefix/Sync-S3")
          let prior = try await server.stat("removed.txt")
          let error = await #expect(throws: Failure.self) {
            try await server.apply(.delete, to: "removed.txt")
          }
          #expect(error?.status == 409)
          server.refresh()
          try #require(try await server.stat("removed.txt") == prior)
          let peer = Remote(settings)
          try peer.call(settings.profile.url("removed.txt"), method: "DELETE", headers: ["If-Match: " + prior.etag])
        } else {
          try await server.apply(.delete, to: "removed.txt")
        }
        for name in ["dual.txt", "keep.txt", "same.txt", "push.txt"] {
          try mine.write(to: url(name), options: .atomic)
        }
        try AttributeFixture.attach(url("dual.txt"))
        try AttributeFixture.verify(url("dual.txt"))
        try fm.moveItem(at: url("deleted.txt"), to: url("renamed.txt"))
        try fm.createDirectory(at: url("Vazia"), withIntermediateDirectories: false)
        try Data().write(to: url("zero.txt"))
        try fm.createDirectory(at: url("Lote"), withIntermediateDirectories: false)
        for i in 1...8 { try mine.write(to: url("Lote/arquivo-\(i).txt")) }
        try fm.moveItem(at: url("Lote"), to: url("Lote movido"))
        try fm.createDirectory(at: url("Projeto.pages"), withIntermediateDirectories: false)
        try mine.write(to: url("Projeto.pages/index"))
        let localBefore = try fm.contentsOfDirectory(atPath: point.path).sorted()
        server.refresh()
        let remoteBefore = try await server.list("").sorted { $0.name < $1.name }
        let plan = try await edits.compareServer()
        func item(_ path: String) throws -> EditSession.Proposal {
          try #require(plan.first { $0.path == path })
        }
        #expect(try fm.contentsOfDirectory(atPath: point.path).sorted() == localBefore)
        server.refresh()
        let remoteAfter = try await server.list("").sorted { $0.name < $1.name }
        #expect(remoteBefore == remoteAfter)
        #expect(
          plan.filter { $0.path.hasPrefix("Lote movido/") && $0.difference == .send }.count == 8)
        #expect(!plan.contains { $0.path.contains("Projeto.pages") })
        try fm.removeItem(at: url("Lote movido"))
        try fm.removeItem(at: url("Projeto.pages"))
        try await edits.resolve(item("Vazia"), as: .makeRemoteFolder)
        // Simulate a local metadata commit failure after the data has
        // already reached each destination. Use this fixture's ledger only.
        let ledger = await edits.ledger
        let savedLedger = root.appendingPathComponent("ledger-preserved")
        try fm.moveItem(at: ledger, to: savedLedger)
        try fm.createDirectory(at: ledger, withIntermediateDirectories: false)
        try mine.write(to: ledger.appendingPathComponent("blocked"))
        await #expect(throws: (any Error).self) {
          try await edits.resolve(item("apply.txt"), as: .receive)
        }
        await #expect(throws: (any Error).self) {
          try await edits.resolve(item("zero.txt"), as: .send)
        }
        try fm.removeItem(at: ledger)
        try fm.moveItem(at: savedLedger, to: ledger)
        #expect(try Data(contentsOf: url("apply.txt")) == external)
        let prior = try #require(try await edits.recoveryCopies().first { $0.path == "apply.txt" })
        #expect(try Data(contentsOf: prior.url) == Data("original".utf8))
        let journal = root.appendingPathComponent("Journal").appendingPathComponent(
          settings.profile.id.uuidString)
        let logs = try fm.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil)
        let pending = try PendingUpload(folder: #require(logs.first))
        #expect(pending.state == "unconfirmed" && pending.path == "zero.txt")
        let resumed = try await edits.compareServer()
        for name in ["apply.txt", "zero.txt"] {
          let equal = try #require(resumed.first { $0.path == name })
          #expect(equal.difference == .identical)
          try await edits.resolve(equal, as: .acknowledge)
        }
        print("PASS receive and send after metadata failure", settings.profile.kind)
        #expect(try item("pull.txt").difference == .receive)
        #expect(try item("push.txt").difference == .send)
        #expect(try item("same.txt").difference == .identical)
        #expect(try item("deleted.txt").difference == .localMissing)
        #expect(try item("deleted.txt").possibleMove == "renamed.txt")
        #expect(try item("renamed.txt").possibleMove == "deleted.txt")
        try fm.removeItem(at: url("renamed.txt"))
        #expect(try item("removed.txt").difference == .remoteMissing)
        #expect(try item("dual.txt").difference == .conflict)
        #expect(try item("sectors.bin").difference == .conflict)
        try await put("new.txt", external)
        await #expect(throws: Failure.self) {
          try await edits.resolve(item("new.txt"), as: .receive)
        }
        #expect(!fm.fileExists(atPath: url("new.txt").path))
        try await edits.resolve(item("RemoteFolder"), as: .makeLocalFolder)
        try await edits.resolve(item("RemoteFolder/ação.txt"), as: .receive)
        try await edits.resolve(item("same.txt"), as: .acknowledge)
        try await edits.resolve(item("push.txt"), as: .send)
        let holder = Process()
        let signal = Pipe()
        let release = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = [
          "-c",
          """
          import fcntl, select, sys
          with open(sys.argv[1], 'rb') as stream:
              fcntl.flock(stream, fcntl.LOCK_SH)
              print('Y', end='', flush=True)
              if not select.select([sys.stdin], [], [], 20)[0] or sys.stdin.buffer.read(1) != b'1':
                  raise SystemExit(2)
          print('D', end='', flush=True)
          """,
          url("pull.txt").path,
        ]
        holder.standardInput = release
        holder.standardOutput = signal
        try holder.run()
        // Observe acquisition and release explicitly. Foundation's synchronous
        // process wait can hang on a cooperative worker after the child exited.
        func awaitLock(_ byte: String) throws {
          let read = signal.fileHandleForReading
          var item = pollfd(fd: read.fileDescriptor, events: Int16(POLLIN), revents: 0)
          guard poll(&item, 1, 15_000) > 0, try read.read(upToCount: 1) == Data(byte.utf8)
          else { throw Failure("File holder did not confirm lock state") }
        }
        defer { try? release.fileHandleForWriting.close() }
        try awaitLock("Y")
        await #expect(throws: Failure.self) {
          try await edits.resolve(item("pull.txt"), as: .receive)
        }
        try release.fileHandleForWriting.write(contentsOf: Data("1".utf8))
        try awaitLock("D")
        #expect(try Data(contentsOf: url("pull.txt")) == Data("original".utf8))
        print("PASS busy file", settings.profile.kind)
        try await edits.resolve(item("pull.txt"), as: .receive)
        #expect(try item("dual.txt").metadata.contains([.tags, .resourceFork, .attributes]))
        await #expect(throws: Failure.self) {
          try await edits.resolve(item("dual.txt"), as: .receive)
        }
        try AttributeFixture.verify(url("dual.txt"))
        try await edits.resolve(item("dual.txt"), as: .both)
        try await edits.resolve(item("keep.txt"), as: .send)
        try await edits.resolve(item("deleted.txt"), as: .receive)
        try await edits.resolve(item("removed.txt"), as: .send)
        #expect(try fm.contentsOfDirectory(atPath: edits.recoveryFolder.path).count >= 3)
        let copies = try await edits.recoveryCopies()
        let serverBackup = try #require(copies.first { $0.path == "keep.txt" && !$0.local })
        let macBackup = try #require(copies.first { $0.path == "dual.txt" && $0.local })
        let recoveredTagged = root.appendingPathComponent("recovered-tagged")
        try await edits.exportCopy(macBackup, to: recoveredTagged)
        try AttributeFixture.verify(recoveredTagged)
        let taggedProof = try await edits.requireIndependentCopy(
          macBackup, keeping: recoveredTagged)
        #expect(taggedProof.identical && taggedProof.sameAttributes)
        let exported = root.appendingPathComponent("exported")
        try await edits.exportCopy(serverBackup, to: exported)
        #expect(try Data(contentsOf: exported) == external)
        let proof = try await edits.requireIndependentCopy(serverBackup, keeping: exported)
        #expect(proof.identical && proof.other.text == "external")
        let different = try await edits.compareCopy(macBackup, with: exported)
        #expect(!different.identical && different.backup.text == "my draft")
        #expect(different.other.bytes == different.backup.bytes)
        let hard = root.appendingPathComponent("hard")
        try fm.linkItem(at: serverBackup.url, to: hard)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: exported)
        let inside = edits.recoveryFolder.appendingPathComponent("other")
        try external.write(to: inside)
        for refused in [hard, link, inside, serverBackup.url] {
          await #expect(throws: Failure.self) {
            try await edits.requireIndependentCopy(serverBackup, keeping: refused)
          }
        }
        let duplicate = root.appendingPathComponent("duplicate")
        try mine.write(to: duplicate)
        let untagged = try await edits.compareCopy(macBackup, with: duplicate)
        #expect(untagged.identical && !untagged.sameAttributes)
        await #expect(throws: Failure.self) {
          try await edits.requireIndependentCopy(serverBackup, keeping: duplicate)
        }
        await #expect(throws: Failure.self) {
          try await edits.requireIndependentCopy(macBackup, keeping: duplicate)
        }
        print("PASS recovery comparison and removal guards", settings.profile.kind)
        await #expect(throws: Failure.self) { try await edits.exportCopy(macBackup, to: exported) }
        #expect(try Data(contentsOf: macBackup.url) == mine)
        let altered = root.appendingPathComponent("altered")
        let bad = try FileHandle(forWritingTo: serverBackup.url)
        try bad.write(contentsOf: Data([0]))
        try bad.close()
        await #expect(throws: Failure.self) {
          try await edits.compareCopy(serverBackup, with: exported)
        }
        await #expect(throws: Failure.self) {
          try await edits.exportCopy(serverBackup, to: altered)
        }
        #expect(!fm.fileExists(atPath: altered.path))
        try external.write(to: serverBackup.url)
        let next = try await edits.compareServer()
        let change = try #require(next.first { $0.path == "new.txt" })
        try await edits.resolve(change, as: .receive)
        let stale = try #require(next.first { $0.path == "sectors.bin" })
        let backup = try Data(contentsOf: url("sectors.bin"))
        try mine.write(to: url("sectors.bin"), options: .atomic)
        await #expect(throws: Failure.self) { try await edits.resolve(stale, as: .receive) }
        #expect(try Data(contentsOf: url("sectors.bin")) == mine)
        try backup.write(to: url("sectors.bin"), options: .atomic)
      }
      #expect(try Data(contentsOf: url("pull.txt")) == Data("new size on server".utf8))
      #expect(try Data(contentsOf: url("new.txt")) == external)
      #expect(try Data(contentsOf: url("dual.txt")) == external)
      #expect(try Data(contentsOf: url("RemoteFolder/ação.txt")) == mine)
      let data = try Data(contentsOf: url("sectors.bin"))
      var expected = Data(repeating: 65, count: 4 << 20)
      expected.replaceSubrange(((2 << 20) - 3)..<((2 << 20) + 4), with: "Mountly".utf8)
      let intact = data == expected
      #expect(intact)
      let final = try await edits.compareServer()
      let copy = try #require(final.first { $0.path.hasPrefix("Local-") })
      #expect(try Data(contentsOf: url(copy.path)) == mine)
      try AttributeFixture.verify(url(copy.path))
      print("PASS Mac attributes, Finder tags and resource fork", settings.profile.kind, pass)
      #expect(final.count == 2)
      print("Sync test", settings.profile.kind, pass, final.map(\.path))
    } catch { Issue.record(error) }
    try await Mount.ejectImage(point, owner: bridge)
    bridge.stop()
    rmdir(point.path)
  }
  try fm.removeItem(at: root)
}

// Exercise the read path directly after an actual seven-byte Finder-style patch.
// Do not ask the OS to retry a failed disk sector for several minutes.
private func verifyUnprepared(_ account: Account, root: URL, replace: () async throws -> Void)
  async throws
{
  var alternate = account
  alternate.profile.id = UUID()
  alternate.profile.name += "-Probe"
  if alternate.profile.kind.usesFTP { alternate.profile.exclusiveFTPWriter = true }
  let storage = try Storage(alternate)
  let path = "sectors.bin"
  let old = try await storage.stat(path)
  guard old.versioned else {
    try await replace()
    return
  }
  let bridge = try await Bridge.editing(
    storage, base: root, journals: root.appendingPathComponent("ProbeJournal"))
  let session = try #require(bridge.edits)
  let point = try await Mount.attach(bridge)
  do {
    #expect(try await !session.offlinePlan().ready)
    let file = try FileHandle(forUpdating: point.appendingPathComponent(path))
    try file.seek(toOffset: (2 << 20) - 3)
    try file.write(contentsOf: Data("Mountly".utf8))
    try file.synchronize()
    try file.close()
    try await replace()
    let reads = DiskReads()
    await reads.useOriginals(in: session.archive, sealed: session.sealed)
    storage.refresh()
    await #expect(throws: Failure.self) {
      _ = try await reads.get(storage, path: path, entry: old, offset: 3 << 20, count: 4096)
    }
    await #expect(throws: Failure.self) {
      try await session.prepareOffline(control: DownloadControl()) { _, _ in }
    }
    print("PASS stale sector rejected before offline copy", account.profile.kind)
  } catch {
    try await Mount.ejectImage(point, owner: bridge)
    bridge.stop()
    rmdir(point.path)
    throw error
  }
  try await Mount.ejectImage(point, owner: bridge)
  bridge.stop()
  rmdir(point.path)
}

func verifyTwoDisks(_ account: Account) async throws {
  var one = account
  one.profile.root = one.profile.root.appendingRemote("Clients-" + one.profile.kind.rawValue)
  if one.profile.kind.usesFTP { one.profile.exclusiveFTPWriter = true }
  var two = one
  two.profile.id = UUID()
  two.profile.name += "-B"
  if two.profile.kind.usesFTP { two.profile.exclusiveFTPWriter = true }
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent("clients-" + UUID().uuidString)
  let logs = dir.appendingPathComponent("journal")
  let first = try await Bridge.editing(Storage(one), base: dir, journals: logs)
  let second = try await Bridge.editing(Storage(two), base: dir, journals: logs)
  let a = try #require(first.edits)
  let b = try #require(second.edits)
  let firstMount = try await Mount.attach(first)
  var secondMount: URL?
  do {
    let next = try await Mount.attach(second)
    secondMount = next
    try await a.prepareOffline(control: DownloadControl()) { _, _ in }
    try await b.prepareOffline(control: DownloadControl()) { _, _ in }
    let path = "shared.txt"
    let older = Data("client-A".utf8)
    let newer = Data("client-B".utf8)
    try older.write(to: firstMount.appendingPathComponent(path), options: .atomic)
    try newer.write(to: next.appendingPathComponent(path), options: .atomic)
    let writeB = try #require(try await b.review(only: path).first)
    try await a.publish(#require(try await a.review(only: path).first))
    await #expect(throws: Failure.self) { try await b.publish(writeB) }
    let plan = try await b.compareServer()
    #expect(plan.first?.difference == .conflict)
    let spot = try #require(plan.first)
    try await b.resolve(spot, as: .both)
    #expect(try Data(contentsOf: next.appendingPathComponent(path)) == older)
    let other = try #require(
      try fm.contentsOfDirectory(atPath: next.path).first { $0.hasPrefix("Local-") })
    #expect(try Data(contentsOf: next.appendingPathComponent(other)) == newer)
    if one.profile.kind == .sftp {
      let lost = "lost-reply.txt"
      try newer.write(to: firstMount.appendingPathComponent(lost))
      let item = try #require(try await a.review(only: lost).first)
      await #expect(throws: Failure.self) { try await a.publish(item) }
      let records = try fm.contentsOfDirectory(
        at: logs.appendingPathComponent(one.profile.id.uuidString), includingPropertiesForKeys: nil)
      let pending = try PendingUpload(folder: #require(records.first))
      #expect(pending.state == "unconfirmed")
      #expect(try Data(contentsOf: pending.file) == newer)
      let after = try await a.compareServer()
      let same = try #require(after.first { $0.path == lost })
      #expect(same.difference == .identical)
      try await a.resolve(same, as: .acknowledge)
      #expect(try await a.compareServer().isEmpty)
      print("PASS lost reply after successful SFTP publication")
    }
    print("PASS two disks", one.profile.kind)
  } catch { Issue.record(error) }
  if let secondMount {
    try await Mount.ejectImage(secondMount, owner: second)
    rmdir(secondMount.path)
  }
  try await Mount.ejectImage(firstMount, owner: first)
  rmdir(firstMount.path)
  second.stop()
  first.stop()
  try fm.removeItem(at: dir)
}

@Test func burstStopsUntilReviewed() throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: folder) }
  let drafts = try DraftQueue(folder)
  let now = ContinuousClock.now
  for _ in 0..<40 {
    try drafts.registerEvents(.init(writes: ["same"], touched: ["same"]), at: now)
  }
  #expect(!drafts.needsReview)
  let removed = Set((0..<31).map { "Old-\($0)" })
  try drafts.registerEvents(.init(touched: removed), at: now + .seconds(11))
  #expect(!drafts.needsReview)
  #expect(drafts.paths.count == 1)
  let before = drafts.review
  try drafts.registerEvents(.init(touched: ["last"]), at: now + .seconds(12))
  let restart = try DraftQueue(folder)
  #expect(restart.massChanges && restart.needsReview)
  #expect(removed.isSubset(of: restart.paths.keys))
  try restart.clearReviewed(before)
  #expect(restart.needsReview)
  try restart.clearReviewed(restart.review)
  #expect(!restart.massChanges && !restart.needsReview)
  let bulk = Set((0..<512).map { "Imported-\($0)" })
  try restart.registerEvents(.init(writes: bulk, touched: bulk))
  #expect(restart.massChanges && restart.needsReview)
  #expect(restart.paths.count == 512)
  let full = restart.review
  try restart.register(nil)
  try restart.clearReviewed(full)
  #expect(restart.needsReview && restart.massChanges)
}

@Test func recoveryTextLimit() throws {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: url) }
  for value in [
    Data(), Data([0, 1]), Data([255]), Data(repeating: 65, count: 32 << 10),
    Data(repeating: 65, count: (32 << 10) + 1),
  ] {
    try value.write(to: url)
    let inspected = try EditSession.InspectedFile(url)
    #expect(inspected.digest == (try fileDigest(url)))
    #expect((inspected.text != nil) == (value.isEmpty || value.count == 32 << 10))
    try value.write(to: url, options: .atomic)
    #expect(throws: Failure.self) { try inspected.recheck(url) }
  }
}
