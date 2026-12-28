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
