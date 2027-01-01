import Foundation
import Synchronization
import Testing

@testable import MountCore

private let fixtureEnv = ProcessInfo.processInfo.environment

@Test(.enabled(if: fixtureEnv["MOUNTLY_TEST_PORTS"] != nil))
func integrityRaces() async throws {
  let ports = try #require(fixtureEnv["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap {
    Int($0)
  }
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  for (kind, port) in zip(fixtureProviders, ports) {
    do {
      var p = Profile()
      p.name = "Integrity"
      p.kind = kind
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.known = try #require(fixtureEnv["MOUNTLY_TEST_HOSTS"])
      p.root = "Integrity-" + kind.rawValue
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      }
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      let client = try Storage(Account(p, secret: "test-only"))
      let file = root.appendingPathComponent("upload")
      if kind.usesRename {
        // A marker from an idle or disconnected peer is never a lease we can steal.
        let owner = Remote(Account(p, secret: "test-only"))
        let claims = try owner.reserveNames(["Busy.txt"])
        try Data("waiting".utf8).write(to: file)
        do {
          try await client.apply(.put(file, nil), to: "busy.txt")
          Issue.record("A peer reservation was bypassed")
        } catch let error as Failure { #expect(error.status == 412) }
        let held = try owner.list("").filter { $0.name.hasPrefix("Mountly-lock-") }
        #expect(held.map(\.name) == claims)
        owner.releaseNames(claims)
        try await verifyClaimRecovery(p, client: client, root: root)
        try await client.apply(.put(file, nil), to: "busy.txt")
        try Data("damage-in-transit".utf8).write(to: file)
        await #expect(throws: Failure.self) {
          try await client.apply(.put(file, nil), to: "damaged.txt")
        }
        let items = try await client.list("")
        #expect(!items.contains { $0.name == "damaged.txt" }, "bad temporary published on \(kind)")
        let prior = try await client.stat("prior.txt")
        try Data("collision".utf8).write(to: file)
        await #expect(throws: Failure.self) {
          try await client.apply(.put(file, prior), to: "prior.txt")
        }
        client.refresh()
        let end = try await client.stat("prior.txt")
        let preserved = try await client.read("prior.txt", entry: end, at: 0, count: 9)
        #expect(preserved == Data("writer-B!".utf8), "lost simultaneous writer on \(kind)")
      }
      let inputs = (0..<8).map { root.appendingPathComponent("write-\($0)") }
      for (i, source) in inputs.enumerated() {
        try Data(repeating: UInt8(i), count: 65536).write(to: source)
      }
      let rounds = fixtureEnv["MOUNTLY_CREATE_ROUNDS"].flatMap(Int.init) ?? 1
      try #require((1...200).contains(rounds))
      for iteration in 0..<rounds {
        let path = iteration == 0 ? "race.dat" : "race-\(iteration).dat"
        let clients = try inputs.map { _ in
          p.id = UUID()
          if p.kind.usesFTP { p.exclusiveFTPWriter = true }
          return try Storage(Account(p, secret: "test-only"))
        }
        let winners = await withTaskGroup(of: Int?.self, returning: [Int].self) { group in
          for (i, source) in inputs.enumerated() {
            group.addTask {
              do {
                try await clients[i].apply(.put(source, nil), to: path)
                return i
              } catch let error as Failure where error.status == 412 { return nil } catch {
                Issue.record(
                  error, "Unexpected create failure on \(kind) #\(iteration), writer \(i)")
                return nil
              }
            }
          }
          var successes = [Int]()
          for await value in group { if let value { successes.append(value) } }
          return successes
        }
        for (index, source) in inputs.enumerated() {
          let unchanged =
            try Data(contentsOf: source) == Data(repeating: UInt8(index), count: 65536)
          #expect(unchanged, "lost input \(index) on \(kind)")
        }
        #expect(winners.count == 1, "winning writers on \(kind) #\(iteration)")
        client.refresh()
        let current = try await client.stat(path)
        let bytes = try await client.read(path, entry: current, at: 0, count: 65536)
        if let first = winners.first {
          let correct = bytes == Data(repeating: UInt8(first), count: 65536)
          #expect(correct)
        }
        await #expect(throws: Failure.self) {
          try await client.apply(.move("stale-\(iteration).dat"), to: path, ifMatch: "\"stale\"")
        }
        await #expect(throws: Failure.self) {
          try await client.apply(.delete, to: path, ifMatch: "\"stale\"")
        }
        client.refresh()
        #expect(try await client.stat(path) == current)
        print(
          "Concurrent creates", kind, winners.count, "intact inputs", inputs.count, "round",
          iteration)
      }
    } catch { Issue.record(error, "provider \(kind)") }
  }
}

@Test(.enabled(if: fixtureEnv["MOUNTLY_INTERRUPTED_PORT"] != nil))
func integrityHTTP() async throws {
  var p = Profile()
  p.kind = .dav
  p.port = try #require(fixtureEnv["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.name = "Integrity"
  p.allowPlain = true
  p.host = "127.0.0.1"
  p.readOnly = false
  let client = try Storage(Account(p))
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let old = try await client.stat("false-success")
  let source = root.appendingPathComponent("upload")
  try Data(repeating: 31, count: 4 << 20).write(to: source)
  let failure = await #expect(throws: Failure.self) {
    try await client.apply(.put(source, old), to: "false-success")
  }
  #expect(failure?.status == 412)
  #expect(client.transportHealth.operations["PUT"] == 1)
  #expect(client.transportHealth.operations["MOVE", default: 0] == 0)
  #expect(try Data(contentsOf: source) == Data(repeating: 31, count: 4 << 20))
  for name in ["no-first-tag", "mutating"] {
    let dest = root.appendingPathComponent(name)
    await #expect(throws: Failure.self) {
      try await client.download(name, to: dest, control: DownloadControl()) { _, _ in }
    }
    #expect(!fm.fileExists(atPath: dest.path), "unverified download \(name)")
  }
}

@Test(.enabled(if: fixtureEnv["MOUNTLY_INTERRUPTED_PORT"] != nil))
func integrityS3Copy() async throws {
  let moveLogs = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  defer { try? FileManager.default.removeItem(at: moveLogs) }
  var p = Profile()
  p.kind = .s3
  p.port = try #require(fixtureEnv["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.name = "Copy"
  p.bucket = "mountly-test"
  p.user = "fixture"
  p.allowPlain = true
  p.host = "127.0.0.1"
  p.readOnly = false
  let client = try Storage(Account(p, secret: "test-only"))
  let original = try await client.stat("source")
  await #expect(throws: Failure.self) {
    try await client.apply(.move("ambiguous-init"), to: "source", moveRoot: moveLogs)
  }
  #expect(client.transportHealth.operations["PUT"] == nil)
  #expect(client.transportHealth.operations["DELETE"] == nil)
  await #expect(throws: Failure.self) { try await client.apply(.move("copy"), to: "source", moveRoot: moveLogs) }
  client.refresh()
  let items = try await client.list("")
  #expect(items.contains(original))
  #expect(items.contains { $0.name == "copy" })
  await #expect(throws: Failure.self) {
    try await client.apply(.move("no-attributes"), to: "source", moveRoot: moveLogs)
  }
  client.refresh()
  let after = try await client.list("")
  #expect(after.contains(original))
  #expect(after.contains { $0.name == "no-attributes" })
  let denied = try await client.stat("denied")
  let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: staged) }
  try Data("new".utf8).write(to: staged)
  await #expect(throws: Failure.self) { try await client.apply(.put(staged, denied), to: "denied") }
  #expect(client.transportHealth.operations["PUT"] == nil)
  #expect(client.transportHealth.operations["DELETE"] == nil)
}

@Test(.enabled(if: fixtureEnv["MOUNTLY_INTERRUPTED_PORT"] != nil))
func integrityS3MultipartReview() async throws {
  var p = Profile()
  p.kind = .s3
  p.port = try #require(fixtureEnv["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.name = "Multipart"
  p.bucket = "mountly-test"
  p.user = "fixture"
  p.allowPlain = true
  p.host = "127.0.0.1"
  p.readOnly = false
  let client = try Storage(Account(p, secret: "test-only"))
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  for path in ["review-tag", "review-token", "review-extra"] {
    let journal = try Journal(profile: p, path: path, size: 5, version: "old", base: base)
    let payload = Data("local".utf8)
    try payload.write(to: journal.file)
    try journal.beginUpload(fileDigest(journal.file))
    let lease = try #require(
      try MultipartRecord.attach(p, path: path, file: journal.file, upload: "known"))
    lease.finish()
    let item = IncompleteUpload(
      path: path, id: "known", started: .now, target: p.recoveryTarget(path))
    let review = try await client.reviewUpload(item, base: base)
    try #require(review.origin == .pending && review.bytes == 5)
    await #expect(throws: Failure.self) { try await client.abortReviewed(review) }
    #expect(try PendingUpload(folder: journal.folder).hasVerifiedPayload())
  }
  #expect(client.transportHealth.operations["DELETE"] == nil)
}

@Test func integrityS3Pages() {
  for fields in [
    "", "<IsTruncated>1</IsTruncated>", "<IsTruncated>true</IsTruncated>",
    "<IsTruncated>false</IsTruncated><NextContinuationToken>more</NextContinuationToken>",
    "<IsTruncated>true</IsTruncated><IsTruncated>false</IsTruncated>",
  ] {
    let bad = Data("<ListBucketResult>\(fields)</ListBucketResult>".utf8)
    #expect(throws: Failure.self) { try Listing.s3(bad, prefix: "") }
  }
  let hidden = Data(
    "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>folder/</Key><Size>18</Size></Contents></ListBucketResult>"
      .utf8)
  #expect(throws: Failure.self) { try Listing.s3(hidden, prefix: "folder/") }
}

@Test func integrityOverlappingMounts() throws {
  let guarder = MutationGuard()
  var p = Profile()
  p.host = "server.local"
  p.root = "docs"
  let token = try guarder.reserve(p, ["Ação/report.txt", "archive/report.txt"])
  var q = p
  q.id = UUID()
  q.host = "SERVER.LOCAL"
  q.root = "DOCS/AÇÃO"
  #expect(throws: Failure.self) { try guarder.reserve(q, ["REPORT.txt"]) }
  #expect(throws: Failure.self) { try guarder.reserve(p, ["archive"]) }
  #expect(throws: Failure.self) { try guarder.reserve(p, ["archive/report.txt/child"]) }
  let other = try guarder.reserve(q, ["other.txt"])
  guarder.release(other)
  guarder.release(token)
  guarder.release(try guarder.reserve(q, ["report.txt"]))
}

@Test func integrityQueue() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let queue = try DraftQueue(root)
  try queue.register(["draft"])
  let early = queue.paths["draft"]
  try await withThrowingTaskGroup(of: Void.self) { group in
    for i in 0..<64 {
      group.addTask { try queue.register(["draft", "item-" + String(i)]) }
      group.addTask { try queue.confirmed("draft", event: early) }
    }
    try await group.waitForAll()
  }
  let reloaded = try DraftQueue(root)
  #expect(reloaded.paths.count == 65)
  #expect(reloaded.paths["draft"] != early)
  #expect(reloaded.paths == queue.paths)
}

@Test func s3AttributeValidation() throws {
  let fields = [
    "content-type": "text/plain", "cache-control": "private", "x-amz-meta-name": "custom",
    "authorization": "omit", "x-amz-security-token": "omit", "set-cookie": "omit", "etag": "omit",
  ]
  func attributes(_ elements: String) throws -> S3Metadata {
    try S3Metadata(
      fields: fields, tags: Data("<Tagging><TagSet>\(elements)</TagSet></Tagging>".utf8))
  }
  let item = "<Tag><Key>é</Key><Value>value + 2</Value></Tag>"
  let other = "<Tag><Key>area</Key><Value></Value></Tag>"
  let valid = try attributes(item + other)
  #expect(try attributes(other + item) == valid)
  #expect(valid.headers.count == 4)
  #expect(!valid.headers.contains(where: { $0.contains("omit") }))
  #expect(valid.headers.contains("x-amz-tagging: %C3%A9=value%20%2B%202&area="))
  #expect(throws: Failure.self) { try attributes(item + item) }
  #expect(throws: Failure.self) { try attributes("<Tag><Key>abc</Key></Tag>") }
  #expect(throws: Failure.self) {
    try S3Metadata(
      fields: ["x-amz-meta-k": "bad\r\nvalue"], tags: Data("<Tagging><TagSet/></Tagging>".utf8))
  }
  #expect(throws: Failure.self) { try S3Metadata(fields: fields, tags: Data("<Error/>".utf8)) }
}

#if DEBUG
  /// The competing client must actually publish before the Mac proceeds.
  /// Its own error is not evidence that the original writer detected a conflict.
  private final class ExternalChange: Sendable {
    private let events = Mutex<[String]>([])
    func note(_ step: String) { events.withLock { $0.append(step) } }

    func write(_ path: String, account: Account, from url: URL, expected: Data) throws {
      let first = events.withLock {
        if $0.contains("peer upload") { return false }
        $0.append("peer upload")
        return true
      }
      guard first else { throw Failure("Unexpected second publication") }
      do {
        try Remote(account).call(account.profile.url(path), upload: url)
        note("peer readback")
        // Read on a new connection, independent of both writers.
        let reader = Remote(account)
        guard let entry = try reader.list("").first(where: { $0.name == path }),
          !entry.directory, entry.size == Int64(expected.count),
          try reader.read(path, entry: entry, at: 0, count: expected.count) == expected
        else { throw Failure("The competing fixture did not publish the expected bytes") }
        note("peer verified")
      } catch {
        note("peer failed \(error)")
        throw error
      }
    }

    func requireVerified(_ key: String, refusal: Error) throws {
      let steps = events.withLock { $0 }
      guard steps.contains("peer verified") else {
        let history = steps.joined(separator: " → ")
        throw Failure("\(key) stopped before a verified conflict [\(history)] \(refusal)")
      }
    }
  }

  @Test(.enabled(if: fixtureEnv["MOUNTLY_TEST_PORTS"] != nil), .serialized, arguments: fixtureProviders)
  func integrityExternalWriter(_ kind: Provider) async throws {
    let ports = try #require(fixtureEnv["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap {
      Int($0)
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let index = try #require(fixtureProviders.firstIndex(of: kind))
    try #require(ports.count == fixtureProviders.count)
    let port = ports[index]
    var p = Profile()
    p.kind = kind
    p.name = "External"
    p.host = "127.0.0.1"
    p.port = port
    p.user = "fixture"
    p.allowPlain = true
    p.readOnly = false
    p.known = try #require(fixtureEnv["MOUNTLY_TEST_HOSTS"])
    p.root = "External-" + kind.rawValue
    if kind == .s3 {
      p.bucket = "mountly-test"
      p.root = "prefix/" + p.root
    }
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    let account = Account(p, secret: "test-only")
    let client = try Storage(account)
    let mine = Data("my-edit!".utf8)
    let other = Data("external".utf8)
    let before = Data("baseline".utf8)
    let outside = root.appendingPathComponent("other")
    let original = root.appendingPathComponent("before")
    try other.write(to: outside)
    try before.write(to: original)
    if kind.usesRename {
      let probe = Remote(account)
      try probe.call(p.url("probe-source"), upload: original)
      try probe.call(p.url("probe-target"), upload: outside)
      let source = try #require(try probe.list("").first { $0.name == "probe-source" })
      do {
        if kind.usesFTP {
          // Raw capability probe on two synthetic, disposable files only.
          try probe.ftpCommand([
            "RNFR /" + p.path("probe-source"), "RNTO /" + p.path("probe-target"),
          ])
        } else {
          try probe.sshCommand(
            "rename " + probe.sshArgument(source.name) + " " + probe.sshArgument("probe-target"))
        }
      } catch { /* Inspect the resulting bytes independently. */  }
      let current = try await client.stat("probe-target")
      let result = try await client.read("probe-target", entry: current, at: 0, count: 8)
      #expect(result == before || result == other)
      print("Occupied rename", kind, result == before ? "overwrites" : "refused")
    }
    for replace in [false, true] {
      let path = replace ? "external-update" : "external-create"
      let direct = Remote(account)
      if replace { try direct.call(p.url(path), upload: original) }
      client.refresh()
      let previous = replace ? try await client.stat(path) : nil
      let journal = try Journal(
        profile: p, path: path, size: 8, version: previous?.etag ?? "", base: root)
      try mine.write(to: journal.file)
      let proof = try fileDigest(journal.file)
      try journal.beginUpload(proof)
      let change = ExternalChange()
      try await client.observeWriteStages { change.note($0) }
      try await client.interceptPublication { target in
        guard target == path else { throw Failure("Unexpected target") }
        try change.write(path, account: account, from: outside, expected: other)
        if replace { Thread.sleep(forTimeInterval: 0.35) }
      }
      do {
        try await client.apply(
          .put(journal.file, previous), to: path, expected: proof, journal: journal)
        Issue.record("Published over an external writer on \(kind)")
      } catch {
        try journal.record("unconfirmed")
        let receipt = try PendingUpload(folder: journal.folder)
        try #require(try receipt.hasVerifiedPayload(), "Unconfirmed local payload changed")
        try change.requireVerified("\(kind) \(path)", refusal: error)
      }
      client.refresh()
      let entry = try await client.stat(path)
      let current = try await client.read(path, entry: entry, at: 0, count: 8)
      #expect(current == other, "external writer on \(kind)")
      let saved = try PendingUpload(folder: journal.folder)
      #expect(try saved.hasVerifiedPayload())
      if replace, let backup = saved.locations?.backup {
        let item = try await client.stat(backup)
        #expect(try await client.read(backup, entry: item, at: 0, count: 8) == before)
      }
      print("External write", kind, path, current == other ? "preserved" : "lost")
    }
    if kind != .s3 {
      // The only object named like our backup has been replaced with
      // unrelated bytes of exactly the same length. Never restore it.
      let path = "tampered-backup"
      try Remote(account).call(p.url(path), upload: original)
      client.refresh()
      let prior = try await client.stat(path)
      let journal = try Journal(profile: p, path: path, size: 8, version: prior.etag, base: root)
      try mine.write(to: journal.file)
      let proof = try fileDigest(journal.file)
      try journal.beginUpload(proof)
      try await client.interceptPublication { _ in
        let record = try PendingUpload(folder: journal.folder)
        guard let backup = record.locations?.backup else {
          throw Failure("Missing backup location")
        }
        try Remote(account).call(account.profile.url(backup), upload: outside)
        throw Failure("Interrupted publication")
      }
      await #expect(throws: Failure.self) {
        try await client.apply(
          .put(journal.file, prior), to: path, expected: proof, journal: journal)
      }
      client.refresh()
      let pending = try PendingUpload(folder: journal.folder)
      let backup = try #require(pending.locations?.backup)
      let content = try await client.stat(backup)
      #expect(try await client.read(backup, entry: content, at: 0, count: 8) == other)
      #expect(try await client.list("").allSatisfy { $0.name != path })
      #expect(try pending.hasVerifiedPayload())
      print("PASS changed backup retained without rollback", kind)
    }
  }
#endif

private func verifyClaimRecovery(_ p: Profile, client: Storage, root: URL) async throws {
  let remote = Remote(Account(p, secret: "test-only"))
  let path = "abandoned.txt"
  let local = Data("unconfirmed".utf8)
  let fm = FileManager.default
  let base = root.appendingPathComponent("claims")
  let item: PendingUpload
  let claim: String
  do {
    let writer = try Journal(
      profile: p, path: path, size: Int64(local.count), version: "", base: base)
    try local.write(to: writer.file)
    let content = try fileDigest(writer.file)
    try writer.beginUpload(content)
    let names = try writer.saveLocations(profile: p, path: path, replacing: false, content: content)
    claim = try #require(names.reservation)
    let markers = try remote.reserveNames([path], owner: names.claim)
    #expect(markers == [claim])
    #expect(Profile.writerCode(in: claim, prefix: WriteLocations.prefix(path)) == p.writerCode)
    item = try PendingUpload(folder: writer.folder)
    await #expect(throws: Failure.self) { try await client.reviewClaim(item) }
    withExtendedLifetime(writer) {}
  }
  let duplicate = root.appendingPathComponent("copied", isDirectory: true)
    .appendingPathComponent(p.id.uuidString).appendingPathComponent(item.id.lastPathComponent)
  try fm.createDirectory(at: duplicate.deletingLastPathComponent(), withIntermediateDirectories: true)
  try fm.copyItem(at: item.id, to: duplicate)
  let copied = try PendingUpload(folder: duplicate)
  await #expect(throws: Failure.self) { try await client.reviewClaim(copied) }
  await #expect(throws: Failure.self) { try await client.apply(.delete, to: claim) }
  let cycles = Int(fixtureEnv["MOUNTLY_CLAIM_STRESS"] ?? "") ?? 2
  for i in 0..<cycles {
    do {
      _ = try await client.reviewClaim(item)
      // Reacquire immediately on another descriptor. Dispatch may not
      // have disposed of the preceding operation's closure yet.
      let next = try ClaimWitness(folder: item.id, create: false)
      withExtendedLifetime(next) {}
    } catch {
      print("FAIL reacquire after preview", p.kind, i, error)
      throw error
    }
  }
  let available = try await client.reviewClaim(item)
  #expect(!available.hasOriginal && !available.hasBackup && !available.hasTemporary)
  let child = claim.appendingRemote("owned")
  try remote.mkdir(child)
  await #expect(throws: Failure.self) { try await client.releaseClaim(available) }
  #expect(try remote.list(claim).first?.name == "owned")
  try remote.delete(child, entry: Entry(name: "owned", directory: true))
  let reviewed = try await client.reviewClaim(item)
  do {
    let returned = try ClaimWitness(folder: item.id, create: false)
    await #expect(throws: Failure.self) { try await client.releaseClaim(reviewed) }
    withExtendedLifetime(returned) {}
  }
  let stranger = WriteLocations.marker(path, claim: UUID(), issuer: "000000000000")
  try remote.mkdir(stranger)
  await #expect(throws: Failure.self) { try await client.releaseClaim(reviewed) }
  let disputed = try remote.list("").map(\.name)
  #expect(disputed.contains(stranger) && disputed.contains(claim))
  remote.releaseNames([stranger])
  let old = try await client.reviewClaim(item)
  try remote.call(p.url(path), upload: item.file)
  await #expect(throws: Failure.self) { try await client.releaseClaim(old) }
  let approved = try await client.reviewClaim(item)
  #expect(approved.hasOriginal)
  // A remount has the same profile and can start on the same generation.
  let replacement = try Storage(Account(p, secret: "test-only"))
  try #require(replacement.sessionGeneration == client.sessionGeneration)
  await #expect(throws: Failure.self) { try await replacement.releaseClaim(approved) }
  #expect(await replacement.statistics().requests == 0)
  try #require(try remote.list("").map(\.name).contains(claim))
  client.resetSession()
  let before = await client.statistics().requests
  await #expect(throws: Failure.self) { try await client.releaseClaim(approved) }
  #expect(await client.statistics().requests == before)
  try #require(try remote.list("").map(\.name).contains(claim))
  let final = try await client.reviewClaim(item)
  try await client.releaseClaim(final)
  #expect(try !remote.list("").map(\.name).contains(claim))
  #expect(try remote.digest(path, entry: Entry(name: path, size: Int64(local.count))) == fileDigest(item.file))
  #expect(try PendingUpload(folder: item.id) == item && item.hasVerifiedPayload())
  await #expect(throws: Failure.self) { try await client.releaseClaim(final) }
  print("PASS stopped writer, copied journal, competing claims, busy and changed reservation", p.kind)
}

@Test func releasePreviewWhileWorkerRetainsHandle() throws {
  let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: folder) }
  do {
    let writer = try ClaimWitness(folder: folder, create: true)
    writer.finishReview()
    #expect(throws: Failure.self) { try ClaimWitness(folder: folder, create: false) }
    withExtendedLifetime(writer) {}
  }
  let review = try ClaimWitness(folder: folder, create: false)
  let retained = review
  #expect(throws: Failure.self) { try ClaimWitness(folder: folder, create: false) }
  review.finishReview()
  let next = try ClaimWitness(folder: folder, create: false)
  #expect(next.identity == retained.identity)
  withExtendedLifetime(retained) {}
}

#if DEBUG
  @Test func reviewEndsEvenWhenAnOpenDescriptionHasAnotherReference() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    // Keep a second descriptor for the same open description. Its existence
    // alone does not extend the lifetime of the last logical writer.
    let writerReference: Int32
    do {
      let writer = try ClaimWitness(folder: folder, create: true)
      writerReference = writer.duplicateForTest()
      try #require(writerReference >= 0)
      writer.finishReview()
      #expect(throws: Failure.self) { try ClaimWitness(folder: folder, create: false) }
      withExtendedLifetime(writer) {}
    }
    defer { close(writerReference) }
    let review = try ClaimWitness(folder: folder, create: false)
    let reference = review.duplicateForTest()
    try #require(reference >= 0)
    defer { close(reference) }
    #expect(throws: Failure.self) { try ClaimWitness(folder: folder, create: false) }
    review.finishReview()
    let next = try ClaimWitness(folder: folder, create: false)
    review.finishReview()
    #expect(throws: Failure.self) { try ClaimWitness(folder: folder, create: false) }
    #expect(next.identity == review.identity)
    next.finishReview()
  }
#endif

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_CLAIM_FOLDER"] != nil))
  func independentClaimObserver() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["MOUNTLY_CLAIM_FOLDER"])
    let folder = URL(filePath: path, directoryHint: .isDirectory)
    try #require(folder.lastPathComponent.hasPrefix("mountly-leases-"))
    func checkpoint(_ name: String) async throws {
      try Data().write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
      let deadline = ContinuousClock.now + .seconds(15)
      while !FileManager.default.fileExists(atPath: folder.appendingPathComponent(name + ".go").path) {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(25))
      }
    }
    let retained: Int32
    do {
      let writer = try ClaimWitness(folder: folder, create: true)
      retained = writer.duplicateForTest()
      try #require(retained >= 0)
      writer.finishReview()
      try await checkpoint("writing")
      withExtendedLifetime(writer) {}
    }
    defer { close(retained) }
    try await checkpoint("between")
    #expect(throws: Failure.self) { try ClaimWitness(folder: folder, create: false) }
    try await checkpoint("blocked")
    let review = try ClaimWitness(folder: folder, create: false)
    try await checkpoint("reviewing")
    review.finishReview()
    try await checkpoint("released")
    withExtendedLifetime(review) {}
    print("PASS independent owner, active writer and reviewer cannot overlap")
    try await observeIndependentEditLocks(in: folder, checkpoint: checkpoint)
  }
#endif
