import Foundation
import Testing

@testable import MountCore

private func localImage() async throws -> Bridge {
  var profile = Profile()
  profile.name = "Image"
  profile.kind = .demo
  profile.readOnly = true
  return try await Bridge.local(Storage(Account(profile)))
}

@Test func imageConnectionsReuseReadsAndRetireOnEject() async throws {
  let bridge = try await localImage()
  let url = try await bridge.start().appendingPathComponent("Mountly.dmg")
  let clients = try #require(bridge.imageConnections)
  defer { bridge.stop() }
  let configuration = URLSessionConfiguration.ephemeral
  configuration.httpMaximumConnectionsPerHost = 1
  configuration.urlCache = nil
  let session = URLSession(configuration: configuration)
  defer { session.invalidateAndCancel() }
  var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
  request.httpMethod = "HEAD"
  let (empty, header) = try await session.data(for: request)
  #expect(empty.isEmpty)
  #expect((header as? HTTPURLResponse)?.statusCode == 200)
  request.httpMethod = "GET"
  var samples = [Int: Data]()
  for i in 0..<(ImageConnections.limit + 4) {
    let start = (i % 7) * 512
    request.setValue("bytes=\(start)-\(start + 511)", forHTTPHeaderField: "Range")
    let (bytes, response) = try await session.data(for: request)
    let http = try #require(response as? HTTPURLResponse)
    try #require(http.statusCode == 206 && bytes.count == 512)
    #expect(
      http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(start)-\(start+511)/")
        == true)
    if let first = samples[start] { #expect(bytes == first) }
    samples[start] = bytes
  }
  let stats = clients.statistics
  #expect(stats.requests == ImageConnections.limit + 5)
  #expect(stats.accepted >= 2 && stats.accepted <= 5)
  #expect(stats.live <= 1)
  bridge.stop()
  #expect(clients.statistics.live == 0)
  print("PASS image reads \(stats.requests), \(stats.accepted) connections, clean stop")
}

@Test func imageIdleClientsAreClosedWithoutFurtherRequests() async throws {
  let bridge = try await localImage()
  let url = try await bridge.start().appendingPathComponent("Mountly.dmg")
  let clients = try #require(bridge.imageConnections)
  defer { bridge.stop() }
  let session = URLSession(configuration: .ephemeral)
  defer { session.invalidateAndCancel() }
  var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
  request.setValue("bytes=0-255", forHTTPHeaderField: "Range")
  let (before, _) = try await session.data(for: request)
  try #require(before.count == 256)
  try await Task.sleep(for: .seconds(ImageConnections.idleSeconds + 1))
  let idle = clients.statistics
  #expect(idle.live == 0 && idle.requests == 1)
  let (after, _) = try await session.data(for: request)
  #expect(before == after)
  #expect(clients.statistics.accepted == 2)
}
