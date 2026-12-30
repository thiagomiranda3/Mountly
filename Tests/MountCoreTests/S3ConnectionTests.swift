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

  let newSample = try ProcessSample()
  let from = ContinuousClock.now
  let result = try await testTarget("check", port: port).testConnection()
  #expect(result == .available)
  let elapsed = from.duration(to: .now)
  let short = try ProcessSample()
  print(
    "S3 editor probe", elapsed, "CPU us", short.cpu - newSample.cpu, "peak delta",
    short.peak - newSample.peak, "memory delta",
    Int64(short.memory) - Int64(newSample.memory))

  let oldSample = try ProcessSample()
  let start = ContinuousClock.now
  let baseline = try store("baseline")
  let items = try await baseline.list("")
  #expect(items.count == count)
  let fullTime = start.duration(to: .now)
  let full = try ProcessSample()
  print(
    "S3 editor full", items.count, fullTime, "CPU us", full.cpu - oldSample.cpu, "peak delta",
    full.peak - oldSample.peak)

  #expect(try await store("no-items").checkS3Connection() == .emptyPrefix)
  #expect(try await store("marker").checkS3Connection() == .emptyPrefix)
  #expect(try await store("empty").checkS3Connection() == .emptyBucket)
  #expect(try await store("folder").checkS3Connection() == .available)
  for variant in [
    "wrong-name", "wrong-prefix", "excess", "huge", "cut", "range", "partial", "big-token",
    "no-cursor", "forbidden", "redirect", "missing",
  ] {
    do {
      _ = try await store(variant).checkS3Connection()
      Issue.record("Accepted \(variant)")
    } catch is Failure {}
  }
  let isolated = try store("isolation")
  #expect(try await isolated.checkS3Connection() == .available)
  #expect(try await isolated.list("").map(\.name) == ["fresh.txt"])

  let marker = try #require(env["MOUNTLY_S3_CANCEL_SIGNAL"])
  let independent = testTarget("cancel", port: port)
  let browsing = try Storage(independent)
  let generation = browsing.sessionGeneration
  let pending = Task { try await independent.testConnection() }
  defer { pending.cancel() }
  for _ in 0..<350 {
    if FileManager.default.fileExists(atPath: marker) { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  try #require(FileManager.default.fileExists(atPath: marker))
  let before = ContinuousClock.now
  pending.cancel()
  await #expect(throws: CancellationError.self) { _ = try await pending.value }
  let delay = before.duration(to: .now)
  #expect(delay < .seconds(2))
  #expect(browsing.sessionGeneration == generation)
  #expect(try await browsing.list("", session: generation).map(\.name) == ["fresh.txt"])
  print("PASS cancelled a stalled S3 probe while preserving the other session in", delay)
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
