import Foundation
import Network
import Testing

@testable import MountCore

/// Exercise the actual loopback listener of a new, disposable volume.
struct NetworkVolume {
  let bridge: Bridge
  let root: URL
  let session: URLSession
  private let authorization: String

  init(
    _ storage: Storage, logs: URL = .temporaryDirectory,
    events: @escaping @Sendable (UploadEvent) -> Void = { _ in }
  ) async throws {
    bridge = try Bridge(storage, journalRoot: logs, events: events)
    let file = try bridge.credentialFile()
    defer { try? file.close() }
    func part() throws -> Data {
      let bytes = try #require(try file.read(upToCount: 4))
      try #require(bytes.count == 4)
      let length = bytes.reduce(0) { $0 * 256 + Int($1) }
      try #require((1...128).contains(length))
      return try #require(try file.read(upToCount: length))
    }
    authorization = "Basic " + (try part() + Data([58]) + part()).base64EncodedString()
    let config = URLSessionConfiguration.ephemeral
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 10
    session = URLSession(configuration: config)
    root = try await bridge.start()
  }

  // An isolated benchmark client keeps URLSession allocations outside
  // the server's process. Pass only the disposable demo over a local pipe.
  func sendDemoEndpoint(to writer: FileHandle) throws {
    guard bridge.storage.profile.kind == .demo, root.host == "127.0.0.1" else {
      throw Failure("Expected the local demo")
    }
    try writer.write(
      contentsOf: Data(
        (root.appendingPathComponent("Leia-me.txt").absoluteString
          + "\n" + authorization + "\n").utf8))
  }

  func stop() {
    session.invalidateAndCancel()
    bridge.stop()
  }

  struct Reply {
    let status: Int
    let data: Data
    let response: HTTPURLResponse
    subscript(_ header: String) -> String? { response.value(forHTTPHeaderField: header) }
  }

  func call(_ method: String, _ name: String, _ fields: [String: String], data: Data? = nil)
    async throws -> Reply
  {
    var request = URLRequest(
      url: root.appendingPathComponent(name), cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = method
    request.httpBody = data
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    for (key, value) in fields { request.setValue(value, forHTTPHeaderField: key) }
    let (body, response) = try await session.data(for: request)
    let http = try #require(response as? HTTPURLResponse)
    return Reply(status: http.statusCode, data: body, response: http)
  }
}

@Test func networkVolumeNeverSatisfiesNativeReadsWithShortOrShiftedRanges() async throws {
  var profile = Profile()
  profile.name = "Tail"
  profile.kind = .demo
  let volume = try await NetworkVolume(Storage(Account(profile)))
  defer { volume.stop() }
  let path = "Leia-me.txt"
  let length = Demo.hello.count
  let agent = "WebDAVFS/3.0.0"
  let large = "bytes=\(length-1)-\(length+1_048_574)"
  for requested in [
    large, "bytes=0-\(length)", "bytes=-\(length+1)", "bytes=\(length)-",
    "Bytes=1-99999999999999999999999999999999",
  ] {
    let refused = try await volume.call("GET", path, ["User-Agent": agent, "Range": requested])
    #expect(refused.status == 416 && refused.data.isEmpty)
    #expect(refused["Content-Range"] == "bytes */\(length)")
    #expect(refused["Cache-Control"] == "no-store")
  }
  let valid = try await volume.call(
    "GET", path, ["User-Agent": agent, "Range": "bytes=\(length-1)-\(length-1)"])
  #expect(valid.status == 206 && valid.data == Demo.hello.suffix(1))
  let stale = try await volume.call(
    "GET", path, ["User-Agent": agent, "Range": "bytes=1-2", "If-Range": "\"other\""])
  #expect(stale.status == 412 && stale.data.isEmpty)
  let normal = try await volume.call("GET", path, ["Range": large])
  #expect(normal.status == 206 && normal.data == Demo.hello.suffix(1))
  let full = try await volume.call("GET", path, ["User-Agent": agent])
  #expect(full.status == 200 && full.data == Demo.hello)
}

@Test func networkVolumeValidatesUntaggedReadsBeforeServingBytes() async throws {
  var profile = Profile()
  profile.name = "Conditional"
  profile.kind = .demo
  let volume = try await NetworkVolume(Storage(Account(profile)))
  defer { volume.stop() }
  let path = "Leia-me.txt"
  let head = try await volume.call("HEAD", path, ["If-Match": "\"v0\""])
  #expect(head.status == 412)
  let fullHead = try await volume.call("HEAD", path, ["Range": "bytes=1-2"])
  #expect(fullHead.status == 200 && fullHead["Content-Length"] == String(Demo.hello.count))
  #expect(fullHead["Content-Range"] == nil && fullHead.data.isEmpty)
  let unsupported = try await volume.call("GET", path, ["Range": "records=1-2"])
  #expect(unsupported.status == 200 && unsupported.data == Demo.hello)
  let cased = try await volume.call("GET", path, ["Range": "Bytes=1-2"])
  #expect(cased.status == 206 && cased.data == Demo.hello[1..<3])
  let tagged = try await volume.call("GET", path, ["Range": "bytes=1-2", "If-Match": "\"v0\""])
  #expect(tagged.status == 412 && tagged.data.isEmpty)
  let skipped = try await volume.call("GET", path, ["If-None-Match": "*", "Range": "bytes=10000-"])
  #expect(skipped.status == 304 && skipped.data.isEmpty)
  #expect(skipped["Content-Length"] == nil && skipped["Content-Range"] == nil)
  let exists = try await volume.call("GET", path, ["If-Match": "*", "Range": "bytes=1-2"])
  #expect(exists.status == 206 && exists.data == Demo.hello[1..<3])
  let invalid = try await volume.call("GET", path, ["If-None-Match": "*, \"other\""])
  #expect(invalid.status == 400 && invalid.data.isEmpty)
  for value in ["\"v0\"", "W/\"v0\"", "*", "Thu, 01 Jan 1970 00:00:00 GMT"] {
    let reply = try await volume.call("GET", path, ["Range": "bytes=1-2", "If-Range": value])
    #expect(reply.status == 200 && reply.data == Demo.hello)
    #expect(reply["Content-Range"] == nil)
  }
}

@Test func networkVolumeComparesOpaqueTagListsAndAppliesPrecedence() throws {
  let entry = Entry(
    name: "résumé", modified: Date(timeIntervalSince1970: 1234567890.234), etag: "\"café,\\abc\"")
  let weak = Entry(name: entry.name, etag: "W/" + entry.etag)
  let nfd = entry.etag.decomposedStringWithCanonicalMapping
  #expect(nfd == entry.etag && !entry.etag.utf8.elementsEqual(nfd.utf8))
  let all = try HTTPConditions(["if-match": "W/\"other\", \t\(entry.etag),\"\""])
  #expect(all.singleStrongMatch == nil)
  try all.require(entry)
  #expect(throws: Failure.self) { try all.require(weak) }
  #expect(throws: Failure.self) { try all.require(nil) }
  let other = try HTTPConditions(["if-match": nfd, "if-none-match": "*"])
  #expect(throws: Failure.self) { try other.notModified(entry) }
  try HTTPConditions(["if-none-match": nfd]).require(entry)
  let none = try HTTPConditions(["if-none-match": "W/" + entry.etag + ", \"missing\""])
  try none.require(nil)
  #expect(throws: Failure.self) { try none.require(entry) }
  #expect(try none.notModified(entry))
  #expect(try none.notModified(weak))
  #expect(throws: Failure.self) { try HTTPConditions(["if-match": weak.etag]).require(entry) }
  try HTTPConditions(["if-match": "*"]).require(weak)
  let old = "Thu, 01 Jan 1970 00:00:01 GMT"
  let future = "Sun, 06 Nov 2050 08:49:37 GMT"
  let same = httpDateFormatter().string(from: entry.modified)
  let byDate = try HTTPConditions(["if-modified-since": same])
  #expect(try byDate.notModified(entry))
  #expect(try !byDate.notModified(entry, allowDate: false))
  #expect(try none.notModified(entry, allowDate: false))
  #expect(throws: Failure.self) { try other.notModified(entry, allowDate: false) }
  let both = try HTTPConditions(["if-none-match": entry.etag, "if-modified-since": old])
  #expect(try both.notModified(entry, allowDate: false))
  #expect(try !HTTPConditions(["if-modified-since": old]).notModified(entry))
  #expect(
    try !HTTPConditions(["if-modified-since": future, "if-none-match": nfd]).notModified(entry))
  #expect(throws: Failure.self) { try HTTPConditions(["if-unmodified-since": old]).require(entry) }
  try HTTPConditions(["if-match": entry.etag, "if-unmodified-since": old]).require(entry)
  try HTTPConditions(["if-unmodified-since": "invalid"]).require(entry)
  let empty = Entry(name: "empty", etag: "\"\"")
  try HTTPConditions(["if-match": "\"\""]).require(empty)
  let leadingMark = Entry(name: "mark", etag: "\"\u{301}x\"")
  #expect(leadingMark.versioned)
  try HTTPConditions(["if-match": leadingMark.etag]).require(leadingMark)
  for raw in [
    "", " * , \"x\"", "*,*", "*,", ",", "w/\"a\"", "W/ \"a\"", "a",
    "\"a\" \"b\"", "\"", "W/\"", "\"a\tb\"", "\"a b\"", "\"a\u{7f}\"", "\"a\",*",
    "\"a\"x", "\"a\", unquoted", "\"a\", \"b", "W/*", String(repeating: ",", count: 999),
  ] {
    #expect(throws: Failure.self) { try HTTPConditions(["if-match": raw]) }
    #expect(throws: Failure.self) { try HTTPConditions(["if-none-match": raw]) }
  }
  for v in [weak.etag, same, "bad", "*", nfd] {
    let check = try HTTPConditions(["range": "bytes=3-", "if-range": v])
    #expect(!check.permitsRange(entry))
    #expect(!check.permitsRange(weak))
  }
  #expect(try HTTPConditions(["range": "bytes=0-", "if-range": entry.etag]).permitsRange(entry))
  #expect(try !HTTPConditions(["if-range": "orphan"]).needsCurrentEntry)
}

extension NetworkVolume {
  private func withSocket(
    _ perform: (HTTP, Int) async throws -> Int
  ) async throws -> Int {
    let port = try #require(root.port)
    let endpoint = try #require(NWEndpoint.Port(rawValue: UInt16(port)))
    let conn = NWConnection(host: .ipv4(.loopback), port: endpoint, using: .tcp)
    let timeout = Task {
      do { try await Task.sleep(for: .seconds(20)) } catch { return }
      conn.cancel()
    }
    defer {
      timeout.cancel()
      conn.cancel()
    }
    conn.start(queue: .global())
    let io = HTTP(conn)
    return try await perform(io, port)
  }

  /// URLSession can select a different connection between probes. Exercise
  /// the wire contract on one socket and check exact response boundaries,
  /// including the spaces in "404 Not Found".
  func checkMetadataReuse() async throws {
    let requests = try await withSocket { io, port in
      func check(
        _ method: String, _ path: String, status: Int, keep: Bool, expected: Data = Data()
      ) async throws {
        let body = method == "PROPFIND" ? "<propfind/>" : ""
        let request = [
          "\(method) \(root.appendingPathComponent(path).path) HTTP/1.1",
          "Host: 127.0.0.1:\(port)", "Authorization: \(authorization)",
          "User-Agent: WebDAVFS/3.0.0", "Depth: 0", "Content-Length: \(body.utf8.count)", "", body,
        ].joined(separator: "\r\n")
        try await io.send(Data(request.utf8))
        let reply = try await io.line().split(separator: " ", maxSplits: 2)
        try #require(reply.count == 3 && reply.first == "HTTP/1.1" && Int(reply[1]) == status)
        var fields = [String]()
        while true {
          let field = try await io.line()
          if field.isEmpty { break }
          fields.append(field.lowercased())
          try #require(fields.count <= 32)
        }
        let connection = keep ? "keep-alive" : "close"
        try #require(fields.filter { $0.hasPrefix("connection:") } == ["connection: " + connection])
        try #require(
          fields.filter { $0.hasPrefix("content-length:") } == ["content-length: \(expected.count)"]
        )
        while io.buffer.count < expected.count { try await io.receive() }
        try #require(io.buffer == expected)
        io.buffer.removeAll(keepingCapacity: true)
      }
      for name in [".DS_Store", "absent", "absent", "._Notas"] {
        try await check("PROPFIND", name, status: 404, keep: true)
      }
      try await check("GET", "Leia-me.txt", status: 200, keep: true, expected: Demo.hello)
      try await check("GET", "absent", status: 404, keep: false)
      return bridge.connections.statistics.requests
    }
    #expect(requests == 6)
    #expect(bridge.connections.statistics.accepted == 1)
  }

  #if DEBUG
    /// End the native transfer with only a known prefix in the client's
    /// cache, without acknowledging how far the server wrote to its socket.
    func readPrefixAndClose(
      _ name: String, bytes: Data, count: Int, whileOpen: () async throws -> Void = {}
    ) async throws {
      _ = try await withSocket { io, port in
        let request = [
          "GET \(root.appendingPathComponent(name).path) HTTP/1.1",
          "Host: 127.0.0.1:\(port)", "Authorization: \(authorization)",
          "User-Agent: WebDAVFS/3.0.0", "Connection: close", "", "",
        ]
        try await io.send(Data(request.joined(separator: "\r\n").utf8))
        let head = try await io.headers()
        try #require(head.target == "200" && head.fields["content-length"] == String(bytes.count))
        while io.buffer.count < count { try await io.receive() }
        try #require(io.buffer.prefix(count) == bytes.prefix(count))
        try #require(io.buffer.count < bytes.count)
        try await whileOpen()
        return io.buffer.count
      }
    }

    /// Keep the HEAD and cancelled GET on the same socket. A URLSession
    /// may schedule its GET on a new connection even after a keep-alive.
    func closePendingRead(_ name: String, when pending: () async throws -> Void) async throws {
      let requests = try await withSocket { io, port in
        func send(_ method: String) async throws {
          let fields = [
            "\(method) \(root.appendingPathComponent(name).path) HTTP/1.1",
            "Host: 127.0.0.1:\(port)", "Authorization: \(authorization)",
            "User-Agent: WebDAVFS/3.0.0", "", "",
          ]
          try await io.send(Data(fields.joined(separator: "\r\n").utf8))
        }
        try await send("HEAD")
        let head = try await io.headers()
        try #require(head.target == "200" && head.fields["connection"] == "keep-alive")
        try #require(io.buffer.isEmpty)
        try await send("GET")
        try await pending()
        return bridge.connections.statistics.requests
      }
      #expect(requests == 2)
      #expect(bridge.connections.statistics.accepted == 1)
    }

    /// WebDAVFS can receive a refusal before it starts sending the body,
    /// but wait on the writer until *all* its buffered data has gone out.
    func checkEarlyRefusal(chunked: Bool, stopped: Bool) async throws {
      let tracker = bridge.connections
      func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate(), .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(predicate())
      }
      let result = try await withSocket { io, port in
        let block = Data(repeating: 90, count: 128 << 10)
        let length = block.count * 64 + 17
        let fields = [
          "PUT \(root.appendingPathComponent("Leia-me.txt").path) HTTP/1.1",
          "Host: 127.0.0.1:\(port)", "Authorization: \(authorization)",
          "User-Agent: WebDAVFS/3.0.0", "Connection: keep-alive",
          chunked ? "Transfer-Encoding: chunked" : "Content-Length: \(length)", "", "",
        ].joined(separator: "\r\n")
        try await io.send(Data(fields.utf8))
        let reply = try await io.headers()
        try #require(reply.target == "403" && reply.fields["connection"] == "close")
        try #require(reply.fields["content-length"] == "0")
        try await waitUntil { tracker.timerArmed && tracker.inputDeadline != nil }
        let first = try #require(tracker.inputDeadline)
        if stopped {
          // A stalled client does not keep a volume or its timer alive.
          if chunked { try await io.send(Data("20000\r\n".utf8)) }
          try await io.send(Data(block.prefix(17)))
          tracker.expire(at: first)
        } else {
          for index in 0..<64 {
            if chunked { try await io.send(Data("20000\r\n".utf8)) }
            try await io.send(block)
            if chunked { try await io.send(Data("\r\n".utf8)) }
            if index == 15 {
              // Advance the timer to the first deadline after 2 MiB of
              // progress. A large transfer must still be able to finish.
              try await waitUntil { (tracker.inputDeadline ?? first) > first }
              tracker.expire(at: first)
              try #require(tracker.statistics.live == 1)
            }
          }
          let tail = chunked ? Data("0\r\n\r\n".utf8) : Data(block.prefix(17))
          try await io.send(tail, ending: true)
        }
        try await waitUntil { !tracker.timerArmed && tracker.statistics.live == 0 }
        return tracker.statistics.requests
      }
      #expect(result == 1)
    }
  #endif

  /// URLSession may select another connection without an Authorization
  /// header. Keep both requests on a specific socket for this check.
  func checkAnonymousFollowUp(_ path: String) async throws {
    let result = try await withSocket { io, port in
      let target = root.appendingPathComponent(path).path
      let host = "Host: 127.0.0.1:\(port)"
      let first = "HEAD \(target) HTTP/1.1\r\n\(host)\r\nAuthorization: \(authorization)\r\n\r\n"
      try await io.send(Data(first.utf8))
      let valid = try await io.headers()
      try #require(valid.target == "200" && valid.fields["connection"] == "keep-alive")
      let second = "GET \(target) HTTP/1.1\r\n\(host)\r\n\r\n"
      try await io.send(Data(second.utf8))
      let denied = try await io.headers()
      try #require(denied.fields["connection"] == "close" && denied.fields["content-length"] == "0")
      return try #require(Int(denied.target))
    }
    #expect(result == 401)
  }

  /// Send only the headers first. Another client can finish a replacement
  /// between the real 100 Continue and the delivery of the first body byte.
  fileprivate func conditionalUpload(
    _ path: String, fields: [String], data: Data, onContinue: () async throws -> Void
  ) async throws -> Int {
    try await withSocket { io, port in
      let request =
        [
          "PUT \(root.appendingPathComponent(path).path) HTTP/1.1", "Host: 127.0.0.1:\(port)",
          "Authorization: \(authorization)", "Content-Length: \(data.count)",
          "Expect: 100-continue", "Connection: close",
        ] + fields + ["", ""]
      try await io.send(Data(request.joined(separator: "\r\n").utf8))
      func status() async throws -> Int {
        let line = try await io.line().split(separator: " ")
        try #require(line.count >= 2)
        return try #require(Int(line[1]))
      }
      let early = try await status()
      guard early == 100 else { return early }
      let end = try await io.line()
      try #require(end.isEmpty)
      try await onContinue()
      try await io.send(data)
      return try await status()
    }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BRIDGE_TEST_ROOT"] != nil))
func networkVolumeVersionLab() async throws {
  let env = ProcessInfo.processInfo.environment
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").compactMap { Int($0) })
  try #require(ports.count == fixtureProviders.count)
  let logs = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: logs) }
  for (kind, port) in zip(fixtureProviders, ports) where kind == .dav || kind == .s3 {
    var profile = Profile()
    profile.name = "Versioned"
    profile.host = "127.0.0.1"
    profile.kind = kind
    profile.user = "fixture"
    profile.port = port
    profile.root = "bridge-test"
    profile.allowPlain = true
    profile.readOnly = false
    profile.localDisk = false
    if profile.kind.usesFTP { profile.exclusiveFTPWriter = true }
    profile.ttl = 60
    if kind == .s3 { profile.bucket = "mountly-test" }
    try await checkNetworkVolume(profile, logs: logs)
  }
}

private func checkNetworkVolume(_ profile: Profile, logs: URL) async throws {
  func newVolume(_ p: Profile) async throws -> NetworkVolume {
    try await NetworkVolume(Storage(Account(p, secret: "test-only")), logs: logs)
  }
  let a = try await newVolume(profile)
  defer { a.stop() }
  var other = profile
  other.id = UUID()
  if other.kind.usesFTP { other.exclusiveFTPWriter = true }
  let b = try await newVolume(other)
  defer { b.stop() }
  let path = "version.bin"
  let original = Data("original".utf8)
  let updated = Data("replaced".utf8)
  let mine = Data("my-local-edit".utf8)
  let first = try await a.call("GET", path, ["Range": "bytes=0-2"])
  try #require(first.status == 206 && first.data == original.prefix(3))
  let tag = try #require(first["ETag"])
  try #require(Entry(name: path, etag: tag).versioned)
  let before = await a.bridge.storage.statistics()
  let neighbor = try await b.call("PUT", "neighbor.bin", ["If-None-Match": "*"], data: mine)
  try #require(neighbor.status == 201)
  let same = try await a.call("GET", path, ["If-Range": tag, "Range": "bytes=3-"])
  #expect(same.status == 206 && same.data == original.dropFirst(3))
  let unchanged = try await a.call("GET", path, ["If-None-Match": "\"ignored\", W/\(tag)"])
  #expect(unchanged.status == 304 && unchanged.data.isEmpty && unchanged["ETag"] == tag)
  let strong = try await a.call("GET", path, ["If-Match": "\"a,b\", \(tag)"])
  #expect(strong.status == 200 && strong.data == original)
  let weak = try await a.call("HEAD", path, ["If-Match": "W/\(tag)"])
  #expect(weak.status == 412)
  // A point query must not silently replace the whole directory.
  let after = await a.bridge.storage.statistics()
  #expect(after.entries == before.entries)
  let rejected = [
    (["If-Match: \"earlier\""], 412),
    (["If-Match: W/\(tag)"], 412),
    (["If-None-Match: *"], 412),
    (["If-None-Match: \(tag)", "If-None-Match: \"ignored\""], 412),
    (["If-None-Match: *", "If-None-Match: \"ignored\""], 400),
    (["If-Match: \(tag)", "If-None-Match: W/\(tag)"], 412),
    (["If-Match: \"broken"], 400),
    (["If-Range: \(tag)", "If-Range: \(tag)"], 400),
  ]
  for (headers, status) in rejected {
    let result = try await a.conditionalUpload(path, fields: headers, data: mine) {
      Issue.record("Unexpected 100 Continue for rejected upload")
    }
    #expect(result == status, "\(headers)")
  }
  let pendingRoot = logs.appendingPathComponent(profile.id.uuidString)
  #expect(!FileManager.default.fileExists(atPath: pendingRoot.path))
  let write = try await b.call("PUT", path, ["If-Match": "\"a,b\", \(tag)"], data: updated)
  try #require(write.status == 204, "\(profile.kind) replacement")
  let resumed = try await a.call("GET", path, ["If-Range": tag, "Range": "bytes=3-"])
  #expect(resumed.status == 200 && resumed.data == updated)
  #expect(resumed["Content-Range"] == nil && resumed["ETag"] != tag)
  let now = try #require(resumed["ETag"])
  let refreshed = await a.bridge.storage.statistics()
  #expect(refreshed.entries > before.entries)
  let oldRead = try await a.call("GET", path, ["If-Match": tag, "Range": "bytes=3-"])
  #expect(oldRead.status == 412 && oldRead.data.isEmpty)
  let stale = try await a.call("HEAD", path, ["If-None-Match": tag])
  #expect(stale.status == 200 && stale["ETag"] == now)
  let target = a.root.appendingPathComponent("moved.bin")
  for method in ["DELETE", "MOVE", "MKCOL"] {
    let result = try await a.call(
      method, path, ["If-None-Match": "W/\(now)", "Destination": target.absoluteString])
    #expect(result.status == 412, "\(profile.kind) \(method)")
  }
  var safe = profile
  safe.id = UUID()
  if safe.kind.usesFTP { safe.exclusiveFTPWriter = true }
  safe.protectFinderDeletes = true
  let protected = try await newVolume(safe)
  defer { protected.stop() }
  // A refused read must not create a witness for a later blind deletion.
  let refused = try await protected.call("GET", "retained.bin", ["If-Match": "\"outdated\""])
  #expect(refused.status == 412)
  let blind = try await protected.call("DELETE", "retained.bin", ["If-Match": "*"])
  #expect(blind.status == 412)
  let seen = try await protected.call("HEAD", "retained.bin", [:])
  let present = try #require(seen["ETag"])
  let forbidden = try await protected.call("DELETE", "retained.bin", ["If-None-Match": present])
  #expect(forbidden.status == 412)
  let preserved = try await b.call("GET", "retained.bin", ["If-Match": present])
  #expect(preserved.data == original)
  let missing = try await a.call("PUT", "new.bin", ["If-Match": "*"], data: mine)
  #expect(missing.status == 412)
  let created = try await a.call("PUT", "new.bin", ["If-None-Match": "*"], data: mine)
  #expect(created.status == 201)
  let duplicate = try await b.call("PUT", "new.bin", ["If-None-Match": "*"], data: updated)
  #expect(duplicate.status == 412)
  let kept = try await b.call("GET", "new.bin", ["If-Match": "*"])
  #expect(kept.data == mine)
  let race = "race.bin"
  let start = try await a.call("HEAD", race, [:])
  let previous = try #require(start["ETag"])
  let changed = try await a.conditionalUpload(race, fields: ["If-Match: \(previous)"], data: mine) {
    let concurrent = try await b.call("PUT", race, ["If-Match": previous], data: updated)
    try #require(concurrent.status == 204)
  }
  #expect(changed == 412)
  let winner = try await a.call("GET", race, ["If-Match": "*"])
  #expect(winner.status == 200 && winner.data == updated)
  let files = try FileManager.default.contentsOfDirectory(
    at: pendingRoot, includingPropertiesForKeys: nil)
  let pending = try PendingUpload(folder: #require(files.first))
  #expect(files.count == 1 && pending.state == "conflict")
  #expect(try pending.hasVerifiedPayload())
  #expect(try Data(contentsOf: pending.file) == mine)
  let normal = try await b.call("GET", path, ["If-Match": "*"])
  #expect(normal.data == updated)
  // The bridge is retired between 100 Continue and the first byte.
  // The admitted write must finish even with an idle socket next to it.
  let closing = try await newVolume(profile)
  defer { closing.stop() }
  let read = try await closing.call("HEAD", path, [:])
  try #require(read.status == 200 && read["Connection"] == "keep-alive")
  let bytes = Data(repeating: 0x65, count: 131073)
  let retiringPath = "finishing.bin"
  let result = try await closing.conditionalUpload(
    retiringPath, fields: ["If-None-Match: *"], data: bytes
  ) {
    try #require(closing.bridge.connections.statistics.live == 2)
    closing.bridge.stop()
  }
  try #require(result == 201)
  let independent = try await newVolume(other)
  defer { independent.stop() }
  let checked = try await independent.call("GET", retiringPath, ["If-Match": "*"])
  try #require(checked.status == 200 && checked.data == bytes)
  print("PASS admitted write at bridge shutdown", profile.kind, checked.data.count)
  print(
    "PASS conditional ranges, pre-body rejection, concurrent edit preserved, exclusive create",
    profile.kind)
}
