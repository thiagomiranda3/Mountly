import Foundation
import Testing

@testable import MountCore

/// Same account, queue, warm directory and hot bytes. Only the dispatch
/// path changes. This is not a Finder latency measurement.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LOOKUP_COST"] != nil))
func cachedLookupCost() async throws {
  let env = ProcessInfo.processInfo.environment
  let n = try #require(env["MOUNTLY_LOOKUP_COST"].flatMap(Int.init))
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  let index = try #require(fixtureProviders.firstIndex(of: .s3))
  try #require(ports.count == fixtureProviders.count && (100...200_000).contains(n))
  var profile = Profile()
  profile.name = "Lookup cost"
  profile.kind = .s3
  profile.host = "127.0.0.1"
  profile.port = ports[index]
  profile.user = "fixture"
  profile.allowPlain = true
  profile.bucket = "mountly-test"
  profile.root = "prefix/Integrity-S3"
  profile.ttl = 3600
  profile.readOnly = false
  let store = try Storage(Account(profile, secret: "test-only"))
  let name = "prior.txt"
  let expected = try await store.stat(name)
  let bytes = try await store.read(name, entry: expected, at: 0, count: 9)
  try #require(bytes == Data("original!".utf8))
  let prior = store.transportHealth.requests
  for cycle in 0..<6 {
    for browsing in cycle.isMultiple(of: 2) ? [true, false] : [false, true] {
      let before = try ProcessSample()
      let start = DispatchTime.now().uptimeNanoseconds
      var total = 0
      for _ in 0..<n {
        let found = try await store.stat(name, browsing: browsing)
        guard found.matchesExactly(expected) else { throw Failure("Different entry") }
        let result = try await store.read(name, entry: found, at: 0, count: 9, browsing: browsing)
        guard result == bytes else { throw Failure("Different bytes") }
        total += result.count
      }
      let ns = DispatchTime.now().uptimeNanoseconds - start
      let after = try ProcessSample()
      let requests = store.transportHealth.requests - prior
      print(
        "LOOKUP_COST cycle=\(cycle) browsing=\(browsing) count=\(n) ns=\(ns / UInt64(n)) "
          + "cpu_ns=\((after.cpu-before.cpu)*1000/Int64(n)) net=\(requests) "
          + "mem=\(after.memory) peak=\(after.peak)")
      try #require(requests == 0 && total == n * bytes.count)
    }
  }
}
