import Foundation
import Testing

@testable import MountCore

private func testTarget(_ variant: String, port: Int) -> Account {
  var p = Profile()
  p.name = "Volume"
  p.kind = .s3
  p.host = "127.0.0.1"
  p.port = port
  p.allowPlain = true
  p.bucket = "probe-" + variant
  p.root = variant == "empty" ? "" : "Café & Cia/100% + teste"
  p.user = "fixture"
  p.readOnly = false
  return Account(p, secret: "local-example")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_S3_PROBE_PORT"] != nil))
func s3EditorProbeRoundTrip() async throws {
  let env = ProcessInfo.processInfo.environment
  let port = try #require(env["MOUNTLY_S3_PROBE_PORT"].flatMap(Int.init))
  let count = try #require(env["MOUNTLY_S3_PROBE_COUNT"].flatMap(Int.init))
  func store(_ name: String) throws -> Storage { try Storage(testTarget(name, port: port)) }

  try await EditorProbeLab.compare(
    "S3", check: testTarget("check", port: port), baseline: testTarget("baseline", port: port),
    count: count)

  #expect(try await store("no-items").checkConnection() == .emptyPrefix)
  #expect(try await store("marker").checkConnection() == .emptyPrefix)
  #expect(try await store("empty").checkConnection() == .emptyBucket)
  #expect(try await store("folder").checkConnection() == .available)
  for variant in [
    "wrong-name", "wrong-prefix", "excess", "huge", "cut", "range", "partial", "big-token",
    "no-cursor", "forbidden", "redirect", "missing",
  ] {
    do {
      _ = try await store(variant).checkConnection()
      Issue.record("Accepted \(variant)")
    } catch is Failure {}
  }
  let isolated = try store("isolation")
  #expect(try await isolated.checkConnection() == .available)
  #expect(try await isolated.list("").map(\.name) == ["fresh.txt"])

  let marker = try #require(env["MOUNTLY_S3_CANCEL_SIGNAL"])
  try await EditorProbeLab.cancel(testTarget("cancel", port: port), after: marker)
  print("PASS S3 editor only one prefix, no file downloads or writes, interrupted pages rejected")
}

@Test func s3EditorChecksTheBucketAndPrefixEvenForEmptyReplies() throws {
  let xml =
    "<ListBucketResult><Name>example</Name><Prefix>Folder/</Prefix><KeyCount>0</KeyCount><IsTruncated>false</IsTruncated></ListBucketResult>"
  #expect(try Listing.s3(Data(xml.utf8), prefix: "Folder/", bucket: "example").0.isEmpty)
  #expect(throws: Failure.self) {
    _ = try Listing.s3(Data(xml.utf8), prefix: "Folder/", bucket: "other")
  }
  #expect(throws: Failure.self) {
    _ = try Listing.s3(Data(xml.utf8), prefix: "folder/", bucket: "example")
  }
  let duplicate = xml.replacingOccurrences(of: "<Prefix>", with: "<Name>example</Name><Prefix>")
  #expect(throws: Failure.self) {
    _ = try Listing.s3(Data(duplicate.utf8), prefix: "Folder/", bucket: "example")
  }
}
