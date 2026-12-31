import Foundation
import Testing

@testable import MountCore

// Same order as DIRECT in scripts/fixture_protocols.py.
let fixtureProviders: [Provider] = [.sftp, .ftp, .dav, .s3, .ftps, .implicitFTPS]

@Test func demo() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Teste"
  let storage = try Storage(Account(p))
  let file = try await storage.stat("Exemplos/100 GiB.bin")
  let result = try await storage.read(
    "Exemplos/100 GiB.bin", entry: file, at: 50 << 30, count: 1 << 20)
  #expect(result.count == 1 << 20)
  #expect(try await storage.metrics().0 == 0)
  await #expect(throws: Failure.self) { try await storage.apply(.delete, to: "Leia-me.txt") }
}
@Test func invalidPaths() throws {
  for path in ["../etc", "a/./b", "bad\nname", "a/\0"] {
    #expect(throws: Failure.self) { try pathParts(path) }
  }
  #expect(throws: Failure.self) {
    try Listing.checked([Entry(name: "x"), Entry(name: "x", directory: true)])
  }
}
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
func providers() async throws {
  let moveLogs = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  defer { try? FileManager.default.removeItem(at: moveLogs) }
  let env = ProcessInfo.processInfo.environment
  guard let ports = env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap({ Int($0) }) else {
    return
  }
  try #require(ports.count == fixtureProviders.count)
  for (kind, port) in zip(fixtureProviders, ports) {
    do {
      var p = Profile()
      p.kind = kind
      p.name = "Mountly-" + String(p.id.uuidString.prefix(8))
      p.port = port
      p.host = "127.0.0.1"
      p.user = "fixture"
      p.known = env["MOUNTLY_TEST_HOSTS"]!
      p.allowPlain = true
      p.readOnly = false
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix"
      }
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      if env["MOUNTLY_WRITE_DISK_TEST"] == "1" {
        var sync = p
        sync.localEdits = true
        try await verifyReconciliation(Account(sync, secret: "test-only"))
        try await verifyTwoDisks(Account(sync, secret: "test-only"))
        if env["MOUNTLY_SYNC_ONLY"] == "1" { continue }
      }
      if kind == .s3 && env["MOUNTLY_VERSIONS"] == "1" {
        var history = p
        history.root = "history"
        history.bucket = "mountly-history"
        history.readOnly = true
        try await verifyHistory(Account(history,secret:"test-only"))
      }
      if kind == .s3 && env["MOUNTLY_METADATA"] == "1" {
        var scoped = p
        scoped.root = "metadata"
        let client = try Storage(Account(scoped, secret: "test-only"))
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        for (path, size) in [("simple", 5), ("large", (16 << 20) + 1)] {
          try Data(repeating:42,count:size).write(to:temp)
          let previous = try await client.stat(path)
          try await client.apply(.put(temp, previous), to: path)
        }
        try await client.apply(.move("moved"), to: "move", moveRoot: moveLogs)
        try await verifyServerCopy(client, account: Account(scoped, secret: "test-only"))
      }
      // Cache hit assertions use the production timeout. A busy Swift test pool
      // can suspend this task for more than a second between consecutive reads.
      let storage = try Storage(Account(p, secret: "test-only"))
      if env["MOUNTLY_EXPLORER"] == "1" {
        let source = Account(p, secret: "test-only")
        try await verifyFolderCopy(source)
        if kind != .s3 {
          try await verifyDelivery(source, port: ports[3])
        }
        let browser = try source.browser()
        let page = try await browser.browse("")
        #expect(page.items.contains(where: { $0.name == "Ação 1.txt" }))
        #expect(!browser.profile.canWrite)
        #expect(await browser.statistics().bytes == 0)
        if kind == .s3 || kind == .dav {
          try await verifyRangeCache(source)
        }
        if kind == .s3 {
          var pick = source
          try await verifySharedRanges(source)
          try await verifyS3Additions(source)
          pick.profile.root = "conflict"
          let incompatible = try pick.browser()
          do {
            _ = try await LocalImage.build(incompatible)
            Issue.record("Case collision was accepted")
          } catch let error as Failure {
            #expect(error.message.contains("/Eventos/Item"))
            #expect(error.message.contains("/Eventos/ıtem"))
          }
          let stats = await incompatible.statistics()
          #expect(stats.requests == 2 && stats.bytes == 0)
          #expect(try await incompatible.list("Eventos").count == 2)
          pick.profile.root = "pick"
          let pages = try pick.browser()
          let first = try await pages.browse("")
          #expect(first.items.count == 60)
          #expect(await pages.statistics().requests == 1)
          let next = try #require(first.next)
          let second = try await pages.browse("", cursor: next)
          #expect(second.items.count == 3 && second.next == nil)
          let folder = try #require(second.items.last)
          #expect(folder.directory)
          let nested = try await pages.browse(folder.name)
          #expect(nested.items.map(\.name) == ["child"])
          #expect(await pages.statistics().requests == 3)
          #expect(await pages.statistics().bytes == 0)
          // A partial page never populates the ordinary listing cache.
          #expect(try await pages.list("").count == 63)
          let child = try pick.scoped(to: folder.name + "/child")
          #expect(try await child.browser().browse("").items.map(\.name) == ["file"])
        }
      }
      let file = try await storage.stat("Ação 1.txt")
      #expect(file.size == 16)
      _ = try await storage.list("")
      #expect(try await storage.metrics().0 == 1)
      #expect(try await storage.read(file.name, entry: file, at: 5, count: 4) == Data("5678".utf8))
      try await verifyStream(storage)
      let match = try await storage.search("", query: "ACAO")
      #expect(match.entries.first?.name == file.name)
      if kind == .s3 && env["MOUNTLY_LINK_TEST"] == "1" {
        let canonical = try await storage.filePath(file.name.decomposedStringWithCanonicalMapping)
        #expect(canonical.utf8.elementsEqual(file.name.utf8))
        let url = try await Account(p, secret: "test-only").link(canonical)
        let (data, response) = try await URLSession.shared.data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data.count == 16)
      }
      if kind == .sftp {
        var keyProfile = p
        keyProfile.key = try #require(env["MOUNTLY_TEST_KEY"])
        let keyClient = try Storage(Account(keyProfile))
        #expect(try await keyClient.stat("rollback.txt").size == 8)
        let oldVersion = try await storage.stat("rollback.txt")
        let attempted = FileManager.default.temporaryDirectory.appendingPathComponent(
          UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: attempted) }
        try Data("updated".utf8).write(to: attempted)
        await #expect(throws: Failure.self) {
          try await storage.apply(.put(attempted, oldVersion), to: "rollback.txt")
        }
        #expect(
          try await storage.read("rollback.txt", entry: oldVersion, at: 0, count: 8)
            == Data("original".utf8))
        let interrupted =
          Data("fixture-interrupt-upload".utf8) + Data(repeating: 88, count: 1024 * 1024)
        try interrupted.write(to: attempted)
        await #expect(throws: Failure.self) {
          try await storage.apply(.put(attempted, file), to: file.name)
        }
        #expect(try await storage.metrics().1 == false)
        #expect(
          try await storage.read(file.name, entry: file, at: 0, count: 16)
            == Data("0123456789abcdef".utf8))
        #expect(try Data(contentsOf: attempted) == interrupted)
        #expect(try await storage.list("files").count == 1000)
        let before = try await storage.metrics().0
        var times = [Double]()
        for _ in 0..<100 {
          let start = DispatchTime.now().uptimeNanoseconds
          _ = try await storage.list("files")
          times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        #expect(try await storage.metrics().0 == before)
        print("1000 files, cache p95 ms", times.sorted()[94])
      }
      if env["MOUNTLY_WRITE_DISK_TEST"] == "1" {
        var editable = p
        editable.localEdits = true
        editable.id = UUID()
        if editable.kind.usesFTP { editable.exclusiveFTPWriter = true }
        try await verifyEditing(Account(editable, secret: "test-only"))
        if kind == .s3 { try await verifySelectiveOffline(Account(editable, secret: "test-only")) }
      }
      if env["MOUNTLY_LOCAL_TEST"] == "1" {
        var local = p
        local.readOnly = true
        local.localDisk = true
        try await verifyDisk(Account(local, secret: "test-only"))
      }
      if env["MOUNTLY_MOUNT_TEST"] == "1" { try await roundTrip(storage) }
      if p.canWrite {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data("test".utf8).write(to: temp)
        try await storage.apply(.put(temp, nil), to: "new.txt")
        await #expect(throws: Failure.self) {
          try await storage.apply(.put(temp, nil), to: "new.txt")
        }
        let written = try await storage.stat("new.txt")
        #expect(written.size == 4)
        if kind.usesRename || kind == .dav {
          // A preceding native Finder save may have left an empty placeholder
          // or another backup in this folder. Never pick one by listing order.
          let existing = try await storage.list("").filter { $0.name.hasPrefix("Mountly-backup-") }
          let names = Set(existing.map(\.name))
          try Data("updated".utf8).write(to: temp)
          try await storage.apply(.put(temp, written), to: "new.txt")
          let replacement = try await storage.stat("new.txt")
          #expect(replacement.size == 7)
          let backups = try await storage.list("").filter { $0.name.hasPrefix("Mountly-backup-") }
          let created = backups.filter { !names.contains($0.name) }
          #expect(existing.allSatisfy { backups.contains($0) })
          try #require(created.count == 1)
          let old = try #require(created.first)
          #expect(old.size == 4 && !old.directory)
          #expect(
            try await storage.read(old.name, entry: old, at: 0, count: 4) == Data("test".utf8))
          try await storage.apply(.delete, to: old.name)
          let remaining = try await storage.list("").filter { $0.name.hasPrefix("Mountly-backup-") }
          #expect(remaining.count == existing.count && existing.allSatisfy { remaining.contains($0) })
          await #expect(throws: Failure.self) {
            try await storage.apply(.put(temp, written), to: "new.txt")
          }
        }
        if kind == .s3 {
          let recoveryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
          defer { try? FileManager.default.removeItem(at: recoveryRoot) }
          let journal = try Journal(
            profile: p, path: "new.txt", size: 4, version: "", base: recoveryRoot)
          try Data("copy".utf8).write(to: journal.file)
          let incomplete = try PendingUpload(folder: journal.folder)
          await #expect(throws: Failure.self) {
            try await incomplete.recover(using: storage, approved: storage.currentSession)
          }
          try journal.beginUpload(fileDigest(journal.file))
          try journal.record("unconfirmed")
          let pending = try PendingUpload(folder: journal.folder)
          // Reopen the persisted journal after editing the same profile to point at B.
          var changed = p
          changed.root = "other-prefix"
          let redirected = try Storage(Account(changed, secret: "test-only"))
          await #expect(throws: Failure.self) {
            try await pending.recover(using: redirected, approved: redirected.currentSession)
          }
          #expect(await redirected.statistics().requests == 0)
          #expect(try await redirected.list("").isEmpty)
          let recovered = try await pending.recover(
            using: storage, approved: storage.currentSession)
          let copy = try await storage.stat(recovered)
          #expect(
            try await storage.read(recovered, entry: copy, at: 0, count: 4) == Data("copy".utf8))
          #expect(try await storage.stat("new.txt") == written)
          try await storage.apply(.delete, to: recovered)
          let other = try Storage(Account(p, secret: "test-only"))
          try Data("replacement".utf8).write(to: temp)
          try await other.apply(.put(temp, written), to: "new.txt")
          await #expect(throws: Failure.self) {
            try await storage.apply(.put(temp, written), to: "new.txt")
          }
          #expect(try await storage.stat("new.txt").size == 11)
        }
        try await storage.apply(.move("done.txt"), to: "new.txt", moveRoot: moveLogs)
        try await storage.apply(.delete, to: "done.txt")
        try await storage.apply(.mkdir, to: "Example")
        if kind == .s3 {
          let peer = Remote(Account(p, secret: "test-only"))
          func marker() throws -> S3Revision? {
            try peer.history("Example", after: nil, limit: 4, directory: true)
              .versions.first(where: { $0.latest })
          }
          let created = try #require(try marker())
          if created.id == "null" {
            let error = await #expect(throws: Failure.self) {
              try await storage.apply(.delete, to: "Example")
            }
            #expect(error?.status == 409)
            let preserved = try #require(try marker())
            #expect(!preserved.deleted && preserved.id == created.id)
            print("PASS unversioned S3 folder marker preserved")
          } else {
            try await storage.apply(.delete, to: "Example")
            #expect(try marker()?.deleted == true)
            print("PASS versioned S3 folder marker removal")
          }
        } else {
          try await storage.apply(.delete, to: "Example")
        }
        if kind == .s3 {
          let large =
            Data(repeating: 65, count: 8 << 20) + Data(repeating: 66, count: 8 << 20) + Data([67])
          try large.write(to: temp)
          let before = try await storage.metrics().0
          try await storage.apply(.put(temp, nil), to: "large.bin")
          #expect(try await storage.metrics().0 >= before + 6)
          let item = try await storage.stat("large.bin")
          #expect(item.size == large.count)
          let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
          defer { try? FileManager.default.removeItem(at: dir) }
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          let copyDestination = dir.appendingPathComponent("verified-large.bin")
          do {
            let checkpoint = try await CopyCheckpoint(
              profile: p, path: item.name,
              entry: item, destination: copyDestination)
            try checkpoint.append(large.prefix(3 << 20))
            try checkpoint.save()
          }
          let resumed = try Storage(Account(p, secret: "test-only"))
          let selected = try await LocalCopyFolder.inspect(dir)
          let approval = CopyApproval(
            copyDestination, in: selected, from: resumed, generation: resumed.sessionGeneration)
          try await resumed.download(item.name, to: copyDestination, control: DownloadControl(),
            verifiedCopy: true, approval: approval
          ) { _, _ in }
          #expect(try Data(contentsOf: copyDestination) == large)
          #expect(await resumed.statistics().bytes == item.size - (3 << 20))
          for pass in 0..<2 {
            let disk = BlockCache(root: dir)
            disk.configure(bytes: 1 << 20)
            let session = try Storage(Account(p, secret: "test-only"), cache: disk)
            let version = try await session.stat(item.name)
            let prior = try await session.metrics().0
            let result = try await session.read(item.name, entry: version, at: 0, count: 65536)
            #expect(result == large.prefix(65536))
            #expect(try await session.metrics().0 == prior + 1 - pass)
          }
          #expect(
            try await storage.read(item.name, entry: item, at: (8 << 20) - 1, count: 2)
              == Data([65, 66]))
          #expect(
            try await storage.read(item.name, entry: item, at: (16 << 20) - 1, count: 2)
              == Data([66, 67]))
          try await storage.apply(.delete, to: item.name)
        }
      }
      // Exercise expiry in a separate session with a deliberately short timer.
      let idle = try Storage(Account(p, secret: "test-only"), idleSeconds: 1)
      _ = try await idle.stat(file.name)
      let measured = await idle.statistics()
      #expect(measured.connected && measured.entries > 0 && measured.requests == 1)
      try await Task.sleep(for: .milliseconds(600))
      let middle = try await idle.displayStatistics { _ in
        Issue.record("Idle session reported as busy")
      }
      #expect(measured.requests == middle.requests)
      try await Task.sleep(for: .milliseconds(650))
      #expect(try await idle.metrics().1 == false)
      let cold = await idle.statistics()
      #expect(cold.entries == 0 && cold.requests == measured.requests)
      _ = try await idle.list("")
      #expect(await idle.statistics().requests == measured.requests + 1)
      idle.resetSession()
      #expect(await idle.statistics().connected == false)
      #expect(try await idle.stat(file.name).size == 16)
    } catch { Issue.record("Falha \(kind): \(error)") }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_MOUNT_TEST"] == "1"))
func mountedVolume() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Mountly-" + UUID().uuidString.prefix(7)
  let bridge = try Bridge(Storage(Account(p)))
  let url = try await Mount.attach(bridge)
  print("Mounted", url.path)
  do {
    let info = try url.resourceValues(forKeys: [
      .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeNameKey,
    ])
    print(
      "local", info.volumeIsLocal as Any, "readOnly", info.volumeIsReadOnly as Any, "name",
      info.volumeName as Any)
    #expect(info.volumeIsReadOnly == true)
    #expect(info.volumeIsLocal == false)
    #expect(info.volumeName == p.name)
    #expect(throws: (any Error).self) {
      try Data("test".utf8).write(to: url.appendingPathComponent("blocked"))
    }
    let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
    print(names)
    #expect(names.contains("Exemplos"))
    let content = try Data(contentsOf: url.appendingPathComponent("Leia-me.txt"))
    #expect(content == Demo.hello)
    let pdf = try Data(contentsOf: url.appendingPathComponent("Exemplos/Montanha.pdf"))
    #expect(pdf == Demo.pdf)
    let pdfURL = url.appendingPathComponent("Exemplos/Montanha.pdf")
    let capabilities = try url.resourceValues(forKeys: [
      .volumeIsBrowsableKey, .volumeSupportsCaseSensitiveNamesKey, .volumeSupportsSymbolicLinksKey,
      .volumeSupportsExtendedSecurityKey,
    ])
    print(
      "Browsable", capabilities.volumeIsBrowsable as Any, "case sensitive",
      capabilities.volumeSupportsCaseSensitiveNames as Any, "links",
      capabilities.volumeSupportsSymbolicLinks as Any, "extended security",
      capabilities.volumeSupportsExtendedSecurity as Any)
    if ProcessInfo.processInfo.environment["MOUNTLY_QUICKLOOK_TEST"] == "1" {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      try await Mount.launch(
        "/usr/bin/qlmanage", ["-t", "-s", "320", "-o", folder.path, pdfURL.path])
      let thumbnails = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil)
      #expect(thumbnails.contains(where: { $0.pathExtension == "png" }))
    }
  } catch { Issue.record(error) }
  try await Mount.detach(url)
  bridge.stop()
  rmdir(url.path)
}

private func roundTrip(_ storage: Storage) async throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let bridge = try Bridge(storage, journalRoot: base, events: { print("Transfer", $0) })
  let url = try await Mount.attach(bridge)
  do {
    let original = try Data(contentsOf: url.appendingPathComponent("Ação 1.txt"))
    #expect(original.count == 16)
    if storage.profile.kind == .sftp {
      let files = try FileManager.default.contentsOfDirectory(
        atPath: url.appendingPathComponent("files").path)
      #expect(files.count == 1000)
    }
    if storage.profile.canWrite {
      let dest = url.appendingPathComponent("through-" + storage.profile.kind.rawValue + ".txt")
      let data = Data("Mountly test".utf8)
      try data.write(to: dest)
      print("Written via", storage.profile.kind)
      storage.refresh()
      let item = try await storage.stat(dest.lastPathComponent)
      #expect(try await storage.read(item.name, entry: item, at: 0, count: 12) == data)
      // Foundation saves via a temporary sibling, rename and cleanup.
      do {
        let replacement = Data("Replacement via a temporary document".utf8)
        try replacement.write(to: dest, options: .atomic)
        storage.refresh()
        let after = try await storage.stat(dest.lastPathComponent)
        let contents = try await storage.read(
          after.name, entry: after, at: 0, count: Int(after.size))
        #expect(contents == replacement)
        print("Saved through a temporary document", storage.profile.kind)
      }
      try FileManager.default.removeItem(at: dest)
    } else {
      #expect(try url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true)
    }
  } catch { Issue.record(error) }
  try await Mount.detach(url)
  bridge.stop()
  rmdir(url.path)
}

@Test func afterInterruptedSave() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let journal = try Journal(
    profile: Profile(), path: "Pasta/Orçamento.txt", size: 12, version: "v1", base: root)
  let content = Data("doze".utf8)
  try content.write(to: journal.file)
  #expect(try PendingUpload(folder: journal.folder).state == "receiving")
  try journal.beginUpload(fileDigest(journal.file))
  try journal.record("conflict")
  let recovered = try PendingUpload(folder: journal.folder)
  #expect(recovered.version == "v1")
  #expect(recovered.path == "Pasta/Orçamento.txt")
  #expect(recovered.state == "conflict")
  let copy = root.appendingPathComponent("copy")
  #expect(try recovered.export(to: copy))
  #expect(try Data(contentsOf: copy) == content)
  #expect(throws: Failure.self) { try recovered.export(to: copy) }
  let salvage = root.appendingPathComponent("salvage")
  try Data("other".utf8).write(to: journal.file)
  #expect(try !recovered.export(to: salvage))
  #expect(try Data(contentsOf: salvage) == Data("other".utf8))
  #expect(try Data(contentsOf: copy) == content)
  try content.write(to: journal.file)
  try journal.confirmed()
  #expect(!FileManager.default.fileExists(atPath: journal.folder.path))
}

@Test func httpRanges() throws {
  #expect(try Bridge.range("bytes=5-10", size: 20) == 5..<11)
  #expect(try Bridge.range("bytes=-5", size: 20) == 15..<20)
  #expect(try Bridge.range("bytes=7-", size: 20) == 7..<20)
  #expect(try Bridge.range("bytes=3-99", size: 20) == 3..<20)
  for header in ["bytes=-", "bytes=30-", "bytes=-0", "bytes=3-2", "bytes=2-4,9-10"] {
    #expect(throws: Failure.self) { try Bridge.range(header, size: 20) }
  }
}
@Test func requestBoundaries() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Volume"
  let server = try Bridge(Storage(Account(p)))
  let url = try await server.start()
  defer { server.stop() }
  let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
  let (_, response) = try await URLSession.shared.data(for: request)
  #expect((response as? HTTPURLResponse)?.statusCode == 401)
}
@Test func listingPagination() throws {
  let page = Data(
    """
    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
      <IsTruncated>true</IsTruncated><NextContinuationToken>t+1</NextContinuationToken>
      <Contents><Key>prefix/a &amp; b</Key><Size>12</Size><ETag>"1"</ETag></Contents>
      <CommonPrefixes><Prefix>prefix/pasta/</Prefix></CommonPrefixes>
    </ListBucketResult>
    """.utf8)
  let (entries, next) = try Listing.s3(page, prefix: "prefix/")
  #expect(entries.map(\.name) == ["a & b", "pasta"])
  #expect(next == "t+1")
  #expect(entries.last?.directory == true)
  #expect(throws: Failure.self) {
    try Listing.checked([Entry(name: "é"), Entry(name: "e\u{0301}")])
  }
}

@Test func validation() throws {
  var p = Profile()
  p.name = "My files"
  p.kind = .ftp
  p.user = "fixture"
  p.host = "localhost"
  #expect(throws: Failure.self) { try p.validate() }
  p.allowPlain = true
  try p.validate()
  p.root = "../elsewhere"
  #expect(throws: Failure.self) { try p.validate() }
  p.root = ""
  p.bandwidth = Int.max
  #expect(throws: Failure.self) { try p.validate() }
}

@Test func nameFilter() async throws {
  for query in [
    "a", "abc", "ação", "ACAO", "Í", "ß", "0", "001.txt", "A!", "_", "[", "@", "Z", "Zzz", "abAB",
    "a very long query",
  ] {
    let filter = NameFilter(query)
    for name in [
      "", "a", "Ação", "Ac\u{0327}a\u{0303}o", "SS", "action", "AbC", "A!@Zz", "zZzZ", "aBaBaB",
      "file-001.TXT", "[a_]", "🗃.txt", "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
    ] {
      let reference =
        name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
      #expect(filter.matches(name) == reference)
    }
  }
  var profile = Profile()
  profile.kind = .demo
  profile.name = "Search"
  let bridge = try Bridge(Storage(Account(profile)))
  #expect(try await bridge.finderPath("Exemplos/Montanha.pdf") == "Exemplos/Montanha.pdf")
  await #expect(throws: Failure.self) { try await bridge.finderPath("Exemplos/Missing") }
  #expect(try await bridge.storage.search("", query: "", skip: Int.max).entries.isEmpty)
}

@Test func scopedProfileIsIndependent() throws {
  var p = Profile()
  p.kind = .s3
  p.root = "/original/"
  p.bucket = "test-bucket"
  p.user = "fixture"
  p.readOnly = false
  p.auto = true
  p.wifi = "test"
  p.localEdits = true
  p.autoUpload = true
  let source = Account(p, secret: "test-only")
  let scoped = try source.scoped(to: "Pasta/Ação")
  #expect(scoped.profile.id != p.id)
  #expect(scoped.profile.readOnly && scoped.profile.usesLocalDisk)
  #expect(scoped.profile.root == "original/Pasta/Ação")
  #expect(scoped.profile.name == "Ação")
  #expect(!scoped.profile.auto && scoped.profile.wifi == nil && scoped.profile.autoUpload == nil)
  #expect(source.profile == p)
  #expect(throws: Failure.self) { try source.scoped(to: "../other") }
  #expect(throws: Failure.self) { try source.scoped(to: "") }
}
