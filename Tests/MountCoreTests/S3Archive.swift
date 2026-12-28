import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func glacierRequests() async throws {
  var p = Profile()
  p.kind = .s3
  p.bucket = "mountly-test"
  p.name = "Archive"
  p.host = "127.0.0.1"
  p.allowPlain = true
  p.user = "fixture"
  p.port = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  let reader = try Storage(Account(p, secret: "fixture"))
  p.readOnly = false
  let store = try Storage(Account(p, secret: "fixture"))
  func inspect(_ name: String) async throws -> S3ObjectInfo {
    try await store.objectInfo(name, entry: Entry(name: name, size: 8, etag: "\"\(name)\""))
  }
  let unversioned = try await inspect("cold-null")
  #expect(!unversioned.canRequest)
  let restored = try await inspect("cold-ready")
  #expect(restored.state == .available("Thu, 31 Dec 2026 00:00:00 GMT"))
  #expect(try await inspect("cold-unknown").state == .unknown)
  for item in [unversioned, restored, try await inspect("cold-change")] {
    await #expect(throws: Failure.self) { try await store.restore(item, days: 3, tier: .standard) }
  }
  let item = try await inspect("cold-active")
  #expect(item.canRequest && item.version == "version/1+==")
  await #expect(throws: Failure.self) { try await reader.restore(item, days: 3, tier: .standard) }
  await #expect(throws: Failure.self) { try await store.restore(item, days: 0, tier: .standard) }
  try await store.restore(item, days: 3, tier: .standard)
  #expect(try await inspect("cold-active").state == .restoring)
  await #expect(throws: Failure.self) { try await store.restore(item, days: 3, tier: .standard) }
  let deep = try await inspect("cold-bulk")
  #expect(deep.deep)
  try await store.restore(deep, days: 3, tier: .bulk)
  let lost = try await inspect("cold-lost")
  await #expect(throws: Failure.self) { try await store.restore(lost, days: 3, tier: .standard) }
  #expect(try await inspect("cold-lost").state == .restoring)
  #expect(await reader.statistics().requests == 0)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ARCHIVE_TEST"] == "1"))
func versionedArchive() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",")
  var p = Profile()
  p.kind = .s3
  p.name = "Restore"
  p.host = "127.0.0.1"
  p.port = try #require(Int(ports[3]))
  p.user = "fixture"
  p.readOnly = false
  p.allowPlain = true
  p.bucket = "mountly-archive"
  let store = try Storage(Account(p, secret: "test-only"))
  for name in ["glacier", "deep"] {
    let entry = try await store.stat(name)
    let info = try await store.objectInfo(name, entry: entry)
    try #require(info.canRequest && info.deep == (name == "deep"))
    try await store.restore(info, days: 3, tier: info.deep ? .bulk : .standard)
    let result = try await store.objectInfo(name, entry: entry)
    #expect(!result.canRequest && result.version == info.version)
    print("PASS archive", name, result.state)
  }
}
