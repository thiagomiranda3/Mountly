import Foundation
import Network
import Synchronization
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
  await #expect(throws: Failure.self) { try await bridge.start() }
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
  for i in 0..<(LoopbackConnections.limit + 4) {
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
  #expect(stats.requests == LoopbackConnections.limit + 5)
  #expect(stats.accepted >= 2 && stats.accepted <= 5)
  #expect(stats.live <= 1)
  bridge.stop()
  #expect(clients.statistics.live == 0)
  print("PASS image reads \(stats.requests), \(stats.accepted) connections, clean stop")
}

#if DEBUG
  @Test func imageDeadlinesProtectBodyAndRetireOnlyWaitingConnections() throws {
    let clients = LoopbackConnections()
    defer { clients.stop() }
    // These handles are never started. Advance the deadline check directly.
    let header = NWConnection(host: .ipv4(.loopback), port: 1, using: .tcp)
    let body = NWConnection(host: .ipv4(.loopback), port: 1, using: .tcp)
    let start = DispatchTime.now()
    try #require(clients.accept(header) && clients.accept(body))
    let past = DispatchTime.now() + .seconds(LoopbackConnections.idleSeconds)
    try #require(clients.received(body, reusable: true))
    clients.expire(at: start + .seconds(LoopbackConnections.idleSeconds - 1))
    #expect(clients.statistics.live == 2 && clients.timerArmed)
    clients.expire(at: past)
    #expect(clients.statistics.live == 1 && !clients.timerArmed)
    #expect(!clients.received(header, reusable: false))
    clients.watchInput(body)
    #expect(clients.statistics.live == 1 && clients.timerArmed)
    clients.expire(at: .now() + .seconds(LoopbackConnections.idleSeconds))
    #expect(clients.statistics.live == 0 && !clients.timerArmed)
    clients.watchInput(body)
    #expect(!clients.timerArmed)
    #expect(clients.statistics.accepted == 2 && clients.statistics.requests == 1)
  }
#endif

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
  // A busy runner may deliver the send completion or the one-shot timer
  // late. Observe retirement before making the next request. The simulated
  // deadline test checks the actual timeout without a scheduler dependency.
  let start = ContinuousClock.now
  let limit = start + .seconds(LoopbackConnections.idleSeconds * 3)
  try await Task.sleep(for: .seconds(LoopbackConnections.idleSeconds))
  while clients.statistics.live != 0 && ContinuousClock.now < limit {
    try await Task.sleep(for: .milliseconds(25))
  }
  let idle = clients.statistics
  try #require(idle.live == 0 && idle.requests == 1)
  print(
    "PASS idle image connection retired after \(start.duration(to: .now)) without a new request")
  let (after, _) = try await session.data(for: request)
  #expect(before == after)
  #expect(clients.statistics.accepted == 2)
}

@Test func metadataPaddingIsIndependentOfRemoteObjects() async throws {
  let bridge = try await localImage()
  let url = try await bridge.start().appendingPathComponent("Mountly.dmg")
  defer { bridge.stop() }
  let session = URLSession(configuration: .ephemeral)
  defer { session.invalidateAndCancel() }
  func bytes(_ offset: Int, count: Int) async throws -> Data {
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
    request.setValue("bytes=\(offset)-\(offset + count - 1)", forHTTPHeaderField: "Range")
    let (data, response) = try await session.data(for: request)
    try #require((response as? HTTPURLResponse)?.statusCode == 206 && data.count == count)
    return data
  }
  func little(_ data: Data, at start: Int) -> Int {
    (0..<4).reduce(0) { $0 | Int(data[start + $1]) << ($1 * 8) }
  }
  // Inspect the layout the system really sees, through the image server.
  let boot = try await bytes(0, count: 512)
  let block = 1 << (Int(boot[108]) + Int(boot[109]))
  let heap = little(boot, at: 88) << Int(boot[108])
  let root = heap + (little(boot, at: 96) - 2) * block
  let records = try await bytes(root, count: 512)
  try #require(records[96] == 0x85 && records[128] == 0xc0)
  let first = heap + (little(records, at: 96 + 52) - 2) * block
  let width = 4 << 20
  try #require(first >= width)
  let gap = try await bytes(first - width, count: width)
  #expect(gap.allSatisfy { $0 == 0 })
  // Request the actual file, not just zeroes or metadata. This must reach
  // DiskReads even when the sole cooperative worker is waiting on the volume.
  var request = URLRequest(
    url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
  request.setValue("bytes=\(first)-\(first + Demo.hello.count - 1)", forHTTPHeaderField: "Range")
  try requireSynchronousRead(request, from: session)
}

// Simulate a synchronous system call without a mount or an unbounded kernel
// wait. Run with LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 to catch starvation.
private func requireSynchronousRead(_ request: URLRequest, from session: URLSession) throws {
  let done = DispatchSemaphore(value: 0)
  let matched = Mutex(false)
  let task = session.dataTask(with: request) { data, response, error in
    defer { done.signal() }
    guard error == nil, (response as? HTTPURLResponse)?.statusCode == 206 else { return }
    matched.withLock { $0 = data == Demo.hello }
  }
  defer { task.cancel() }
  task.resume()
  let result = done.wait(timeout: .now() + 3)
  try #require(result == .success, "The image server waited for its own reader")
  #expect(matched.withLock { $0 })
}
