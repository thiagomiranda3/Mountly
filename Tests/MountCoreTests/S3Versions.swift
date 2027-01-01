import CryptoKit
import Foundation
import Testing

@testable import MountCore

func verifyHistory(_ account: Account) async throws {
  let storage = try Storage(account)
  let first = try await storage.history("test.bin", limit: 2)
  let next = try #require(first.next)
  let second = try await storage.history("test.bin", after: next, limit: 2)
  let all = first.versions + second.versions
  #expect(Set(all.map(\.id)).count == 4)
  #expect(all.count == 4)
  #expect(all.filter(\.latest).count == 1)
  #expect(all.filter(\.deleted).count == 1)
  if let cursor = second.next {
    let final = try await storage.history("test.bin", after: cursor, limit: 2)
    #expect(final.versions.isEmpty && final.next == nil)
  }
  #expect(await storage.statistics().bytes == 0)
  let revision = try #require(all.first { $0.entry.size == 4 << 20 })
  let marker = try #require(all.first { $0.deleted })
  let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dest) }
  func save(_ client: Storage, _ item: S3Revision) async throws {
    try await client.download("test.bin", to: dest, control: DownloadControl(), version: item) {
      _, _ in
    }
  }
  var other = account
  other.profile.root = "other"
  let wrong = try Storage(other)
  await #expect(throws: Failure.self) { try await save(wrong, revision) }
  #expect(await wrong.statistics().requests == 0)
  await #expect(throws: Failure.self) { try await save(storage, marker) }
  try await save(storage, revision)
  await #expect(throws: Failure.self) { try await save(storage, revision) }
  let actual = try Data(contentsOf: dest)
  let expected = Data((0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0) })
  let intact = actual == expected
  #expect(intact)
  #expect(await storage.statistics().bytes == 4 << 20)
  print("PASS history with pagination, delete marker and original version recovery")
  try await verifyS3Trash(account)
}

@Test func historyRejectsIncompletePages() throws {
  var profile = Profile()
  profile.kind = .s3
  let xml = "<ListVersionsResult><IsTruncated>true</IsTruncated></ListVersionsResult>"
  #expect(throws: Failure.self) {
    try Listing.versions(Data(xml.utf8), profile: profile, path: "test")
  }
}

@Test func versionWindowAdapts() {
  var policy = VersionWindow()
  func permitted(_ remaining: Int64 = 4 << 20, bandwidth: Int = 0, memory: Bool = true) -> Bool {
    policy.allowsPair(remaining: remaining, bandwidth: bandwidth, memoryOK: memory)
  }
  #expect(!permitted())
  policy.observe(.milliseconds(2), paired: false)
  #expect(!permitted())
  policy.observe(.milliseconds(25), paired: false)
  #expect(permitted())
  #expect(!permitted(1024) && !permitted(bandwidth: 1024) && !permitted(memory: false))
  policy.observe(.milliseconds(29), paired: true)
  #expect(permitted())
  policy.observe(.milliseconds(49), paired: true)
  #expect(!permitted())
}

// Both latency measurements share one loopback server and deliberately
// reserve its only auxiliary connection. Serialize only these experiments.
// The offline test also forces contention in both directions.
@Suite(
  .serialized, .enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
struct SharedReadServer {
  static var port: Int? {
    let env = ProcessInfo.processInfo.environment
    return (env["MOUNTLY_AUXILIARY_TEST_PORT"] ?? env["MOUNTLY_INTERRUPTED_PORT"]).flatMap(Int.init)
  }

  @Test func versionPairing() async throws {
    try await measureVersionPairing()
  }
}

private func measureVersionPairing() async throws {
  var p = Profile()
  p.kind = .s3
  p.bucket = "mountly-delay"
  p.name = "Synthetic"
  p.user = "fixture"
  p.host = "127.0.0.1"
  p.allowPlain = true
  p.port = try #require(SharedReadServer.port)
  let account = Account(p, secret: "test-only")
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: url) }
  func revision(_ name: String) -> S3Revision {
    let entry = Entry(name: name, size: (12 << 20) + 17, etag: "\"snapshot\"")
    return S3Revision(
      id: "v1", path: name, deleted: false, latest: false, entry: entry,
      target: p.recoveryTarget(name))
  }
  func run(serial: Bool) async throws -> Duration {
    let reserved = serial ? VersionLane(account: account, health: TransportHealth()) : nil
    if serial {
      try #require(reserved != nil)
      #expect(VersionLane(account: account, health: TransportHealth()) == nil)
    }
    defer { withExtendedLifetime(reserved) {} }
    let client = try Storage(account)
    let start = ContinuousClock.now
    try await client.download(
      "history", to: url, control: DownloadControl(), verifiedCopy: true,
      version: revision("history")
    ) { _, _ in }
    let elapsed = start.duration(to: .now)
    let data = try Data(contentsOf: url)
    #expect(data.count == (12 << 20) + 17)
    for index in 0...12 {
      let lower = index << 20
      let bytes = data[lower..<min(lower + (1 << 20), data.count)]
      let ordered = bytes == Data(repeating: UInt8(index), count: bytes.count)
      #expect(ordered)
    }
    let stats = await client.statistics()
    #expect(stats.bytes == data.count && stats.requests == 14)
    #expect(client.transportHealth.operations["GET"] == 13)
    try FileManager.default.removeItem(at: url)
    return elapsed
  }
  let baseline = try await run(serial: true)
  let paired = try await run(serial: false)
  print("Version GET latency serial", baseline, "paired", paired)
  let client = try Storage(account)
  let changed = revision("changed")
  await #expect(throws: Failure.self) {
    try await client.download(
      "changed", to: url, control: DownloadControl(), verifiedCopy: true, version: changed
    ) { _, _ in }
  }
  #expect(!FileManager.default.fileExists(atPath: url.path))
  #expect(client.transportHealth.operations["GET"] == 3)
}

@Test func trashPaths() throws {
  let path = "folder/ação 2.txt"
  let sibling = try #require(S3Trash.destination(path))
  #expect(S3Trash.original(sibling) == path)
  #expect(S3Trash.destination(sibling) == nil)
  #expect(S3Trash.original("Mountly-Trash-not-a-uuid-item") == nil)
  #expect(S3Trash.destination(String(repeating: "x", count: 220)) == nil)
  #expect(S3Trash.destination("folder/../other") == nil)
  #expect(S3Trash.destination("/foo") == nil)
}

private func verifyS3Trash(_ readOnly: Account) async throws {
  var account = readOnly
  account.profile.readOnly = false
  let client = try Storage(account)
  let expected = Data("preserve".utf8)
  let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: temp) }
  try Data("conflict".utf8).write(to: temp)
  func content(_ path: String) async throws -> Data {
    client.refresh()
    return try await client.read(path, entry: client.stat(path), at: 0, count: 16)
  }
  func info(_ path: String) async throws -> S3ObjectInfo {
    try await client.objectInfo(path, entry: client.stat(path))
  }
  let path = "recover"
  let review = try await info(path)
  let saved = try #require(S3Trash.destination(path))
  let action = Storage.Change.recycleS3(saved, review)
  let other = try Storage(readOnly)
  await #expect(throws: Failure.self) { try await other.apply(action, to: path) }
  #expect(await other.statistics().requests == 0)
  let replacement = try Storage(account)
  try #require(client.sessionGeneration == replacement.sessionGeneration)
  await #expect(throws: Failure.self) { try await replacement.apply(action, to: path) }
  #expect(await replacement.statistics().requests == 0)
  let approved = client.sessionGeneration
  client.resetSession()
  let before = await client.statistics().requests
  await #expect(throws: Failure.self) {
    try await client.apply(.copyS3(saved, review.entry), to: path, session: approved)
  }
  await #expect(throws: Failure.self) { try await client.apply(action, to: path) }
  #expect(await client.statistics().requests == before)
  let current = try await info(path)
  try #require(current.version == review.version)
  let digest = Data(SHA256.hash(data: expected))
  let prefix = DigestTransfer.RangeProof(
    range: 0..<5, digest: Data(SHA256.hash(data: expected.prefix(5))))
  let tail = DigestTransfer.RangeProof(
    range: 3..<8, digest: Data(SHA256.hash(data: expected.suffix(5))))
  // An ETag and two current identical copies cannot approve bytes
  // different from those seen by the Mac. Reject before publishing.
  for invalid in [
    FinderDelivery(digest: Data(repeating: 0, count: 32)),
    FinderDelivery(digest: digest, ranges: [prefix, .init(range: 3..<8, digest: digest)]),
  ] {
    await #expect(throws: Failure.self) {
      try await client.apply(.recycleS3(saved, current, delivered: invalid), to: path)
    }
    #expect(try await content(path) == expected)
    #expect(try await info(path).version == current.version)
    #expect(try await client.list("").allSatisfy { $0.name != saved })
  }
  let read = FinderDelivery(digest: digest, ranges: [prefix, tail])
  try await client.apply(.recycleS3(saved, current, delivered: read), to: path)
  print("PASS refused mismatched Finder body and suffix before S3 trash, verified both ranges")
  #expect(try await content(saved) == expected)
  let revisions = try await client.history(path)
  #expect(revisions.versions.contains { $0.deleted && $0.latest })
  #expect(revisions.versions.contains { $0.id == review.version })
  let kept = try await client.stat(saved)
  try await client.apply(.copyS3(path, kept), to: saved)
  await #expect(throws: Failure.self) { try await client.apply(.copyS3(path, kept), to: saved) }
  #expect(try await content(path) == expected)
  #expect(try await content(saved) == expected)
  #if DEBUG
    let collision = try #require(S3Trash.destination("collision"))
    let snapshot = account
    try await client.interceptPublication { target in
      guard target == collision else { return }
      let writer = Remote(snapshot)
      try writer.call(snapshot.profile.url(target), headers: ["If-None-Match: *"], upload: temp)
    }
    for key in ["collision", "interrupted", "replaced"] {
      let dest = key == "collision" ? collision : try #require(S3Trash.destination(key))
      let current = try await info(key)
      try await client.observeWriteStages { [weak client] stage in
        guard stage == "trashStored" else { return }
        if key == "interrupted" { client?.resetSession() }
        if key == "replaced" {
          let writer = Remote(snapshot)
          // A new version with exactly the same ETag must block deletion.
          let source = temp.appendingPathExtension("same")
          defer { try? FileManager.default.removeItem(at: source) }
          do {
            try expected.write(to: source)
            try writer.call(snapshot.profile.url(key), upload: source)
          } catch { Issue.record("Replacement failed") }
        }
      }
      await #expect(throws: Failure.self) {
        try await client.apply(.recycleS3(dest, current), to: key)
      }
      #expect(try await content(key) == expected)
      let retained = try await content(dest)
      #expect(retained == (key == "collision" ? Data("conflict".utf8) : expected))
      #expect(try await client.history(key).versions.allSatisfy { !$0.deleted })
    }
  #endif
  print("PASS S3 recycle, restore, collision, interruption and same-ETag replacement")
}
