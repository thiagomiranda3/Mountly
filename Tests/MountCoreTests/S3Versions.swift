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

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func versionPairing() async throws {
  var p = Profile()
  p.kind = .s3
  p.bucket = "mountly-delay"
  p.name = "Synthetic"
  p.user = "fixture"
  p.host = "127.0.0.1"
  p.allowPlain = true
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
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
