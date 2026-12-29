import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_FTP_END_TEST"] != nil))
func ftpReadsToEnd() throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  try #require(ports.count == fixtureProviders.count)
  let iterations = try #require(env["MOUNTLY_FTP_END_TEST"].flatMap(Int.init))
  try #require((1...500).contains(iterations))
  let expected = Data("0123456789abcdef".utf8)
  for (kind, port) in zip(fixtureProviders, ports) where kind.usesFTP {
    var p = Profile()
    p.kind = kind
    p.name = "End of file"
    p.host = "127.0.0.1"
    p.port = port
    p.user = "fixture"
    p.allowPlain = true
    let client = Remote(Account(p, secret: "test-only"))
    let item = try #require(try client.list("").first { $0.name == "Ação 1.txt" })
    try #require(item.size == expected.count)
    var errors = 0
    let start = ContinuousClock.now
    for i in 0..<iterations {
      let offset = i.isMultiple(of: 2) ? 0 : 5
      do {
        let data = try client.read(
          item.name, entry: item, at: Int64(offset), count: expected.count - offset)
        #expect(data == expected.dropFirst(offset))
      } catch {
        errors += 1
        if errors <= 2 { print("FTP end read failed", kind, i, error) }
      }
    }
    print("FTP_EOF", kind, iterations, "reads", start.duration(to: .now), "errors", errors)
    #expect(errors == 0)
    #expect(client.requests == 1 + iterations)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
func integrityFTPChangedSizeAtEnd() throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
  try #require(ports.count == fixtureProviders.count)
  let expected = Data("0123456789abcdef".utf8)
  for (kind, port) in zip(fixtureProviders, ports) where kind.usesFTP {
    var p = Profile()
    p.kind = kind
    p.name = "Changed FTP size"
    p.host = "127.0.0.1"
    p.port = port
    p.user = "fixture"
    p.allowPlain = true
    let client = Remote(Account(p, secret: "test-only"))
    let item = try #require(try client.list("").first { $0.name == "Ação 1.txt" })
    try #require(item.size == expected.count)
    // Simulate metadata from the previous LIST. A too-long RETR must not be
    // accepted as a matching prefix. Both whole files and tails are checked.
    for staleSize in [15, 17] {
      let stale = Entry(name: item.name, size: Int64(staleSize))
      for start in [0, 5] {
        #expect(throws: Failure.self) {
          try client.read(item.name, entry: stale, at: Int64(start), count: staleSize - start)
        }
        let data = try client.read(
          item.name, entry: item, at: Int64(start), count: expected.count - start)
        #expect(data == expected.dropFirst(start))
      }
    }
    let partial = try client.read(item.name, entry: item, at: 5, count: 4)
    #expect(partial == expected.subdata(in: 5..<9))
    let before = client.requests
    #expect(try client.read(item.name, entry: item, at: 16, count: 0).isEmpty)
    #expect(throws: Failure.self) {
      try client.read(item.name, entry: item, at: Int64.max, count: 1)
    }
    #expect(client.requests == before)
    print(
      "PASS FTP complete and tail reads reject stale sizes, bounded middle and empty range", kind)
  }
}
