import Foundation
import Network
import Testing

@testable import MountCore

/// Use the same sequence on the demo, where bytes are in-process, and
/// all six fixture backends, where GET preflights a whole staged read.
extension NetworkVolume {
  func checkReadSequence(_ path: String, bytes: Data) async throws {
    let connections = bridge.connections
    let before = connections.statistics
    let native = ["User-Agent": "WebDAVFS/3.0.0", "Depth": "0"]
    let count = 6
    for i in 0..<count {
      let start = i % (bytes.count - 1)
      var range = native
      range["Range"] = "bytes=\(start)-\(start + 1)"
      let full = try await call("GET", path, native)
      try #require(full.status == 200 && full.data == bytes)
      let partial = try await call("GET", path, range)
      try #require(partial.status == 206 && partial.data == bytes.subdata(in: start..<(start + 2)))
      try #require(partial["Content-Range"] == "bytes \(start)-\(start + 1)/\(bytes.count)")
      let head = try await call("HEAD", path, native)
      try #require(head.status == 200 && head.data.isEmpty)
      let properties = try await call(
        "PROPFIND", path, native, data: Data("<propfind xmlns=\"DAV:\"><allprop/></propfind>".utf8))
      try #require(
        properties.status == 207 && String(decoding: properties.data, as: UTF8.self).contains(path))
      for value in [full, partial, head, properties] {
        try #require(value["Connection"]?.lowercased() == "keep-alive")
      }
    }
    let summary = connections.statistics
    #expect(summary.requests - before.requests == count * 4)
    #expect(summary.accepted - before.accepted <= 2)
    var bad = native
    bad["Range"] = "bytes=\(bytes.count)-"
    let refused = try await call("GET", path, bad)
    try #require(refused.status == 416 && refused.data.isEmpty)
    #expect(refused["Connection"]?.lowercased() == "close")
    let again = try await call("GET", path, native)
    try #require(again.status == 200 && again.data == bytes)
    #expect(connections.statistics.accepted > summary.accepted)
    print(
      "PASS read sequence", bridge.storage.profile.kind.rawValue,
      summary.requests - before.requests, "requests", summary.accepted - before.accepted,
      "connections")
  }
}

private func demoConnection() async throws -> NetworkVolume {
  var p = Profile()
  p.name = "Loopback"
  p.kind = .demo
  p.localDisk = false
  p.readOnly = true
  return try await NetworkVolume(Storage(Account(p)))
}

@Test func loopbackReadsCheckEveryResponseBoundary() async throws {
  let volume = try await demoConnection()
  defer { volume.stop() }
  try await volume.checkReadSequence("Leia-me.txt", bytes: Demo.hello)
  let connections = volume.bridge.connections
  volume.stop()
  #expect(connections.statistics.live == 0)
  #if DEBUG
    #expect(!connections.timerArmed)
  #endif
}

@Test func loopbackSeparatesMetadataProbesFromFailedReads() async throws {
  let volume = try await demoConnection()
  defer { volume.stop() }
  try await volume.checkMetadataReuse()
}

@Test func loopbackRechecksAuthorizationAndRefusesWriteReuse() async throws {
  let volume = try await demoConnection()
  defer { volume.stop() }
  let path = "Leia-me.txt"
  try await volume.checkAnonymousFollowUp(path)
  #expect(volume.bridge.connections.statistics.accepted == 1)
  let again = try await volume.call("GET", path, [:])
  #expect(again.status == 200 && again.data == Demo.hello)
  let denied = try await volume.call("DELETE", path, [:])
  #expect(denied.status == 403 && denied["Connection"] == "close")
  let retry = try await volume.call("GET", path, ["Connection": "close"])
  #expect(retry.status == 200 && retry.data == Demo.hello)
  #expect(retry["Connection"] == "close")
}

#if DEBUG
  @Test(arguments: [false, true], [false, true])
  func loopbackRejectsAPutBeforeTheFirstByteAndClosesAfterward(chunked: Bool, stopped: Bool)
    async throws
  {
    let volume = try await demoConnection()
    defer { volume.stop() }
    // Keep the simulated WebDAVFS client independent of unrelated tests
    // blocking Swift's cooperative pool. The real 5 s server deadline
    // and the socket watchdog remain active for all four combinations.
    let client = DispatchQueue(label: "Test.refusedPUT.client", qos: .userInitiated)
    try await Task(executorPreference: client) {
      try await volume.checkEarlyRefusal(chunked: chunked, stopped: stopped)
    }.value
    let original = try await volume.call("GET", "Leia-me.txt", [:])
    #expect(original.status == 200 && original.data == Demo.hello)
  }

  @Test func loopbackRetirementNeverWaitsForAnotherHeader() throws {
    let clients = LoopbackConnections()
    let waiting = NWConnection(host: .ipv4(.loopback), port: 1, using: .tcp)
    let active = NWConnection(host: .ipv4(.loopback), port: 1, using: .tcp)
    try #require(clients.accept(waiting) && clients.accept(active))
    try #require(clients.received(active, reusable: true))
    clients.stop(finishingActive: true)
    #expect(!clients.timerArmed)
    #expect(!clients.watchInput(active))
    #expect(!clients.received(waiting, reusable: false))
    #expect(!clients.accept(waiting))
    #expect(clients.statistics.live == 0)
    active.cancel()
  }
#endif

@Test func loopbackOnlyReusesAfterTheExactBody() throws {
  var frame = HTTP.ResponseBody()
  #expect(!frame.finished)
  frame.begin(131073)
  try frame.consume(65536)
  try frame.consume(65536)
  #expect(!frame.finished)
  #expect(throws: Failure.self) { try frame.consume(2) }
  #expect(!frame.finished)
  try frame.consume(1)
  #expect(frame.finished)
  #expect(throws: Failure.self) { try frame.consume(1) }
  var head = HTTP.ResponseBody()
  head.begin(0)
  #expect(head.finished)
}
