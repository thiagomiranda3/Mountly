import CryptoKit
import Foundation
import Network

/// Stream request bodies directly. Reuse only after a framed, successful read.
final class HTTP {
  let conn: NWConnection
  var buffer = Data(), sent = false, method = ""
  var reusable = false
  #if DEBUG
    private(set) var testStatus = 0
    private(set) var testSends = 0
  #endif
  struct ResponseBody {
    private var remaining: Int?
    var finished: Bool { remaining == 0 }

    mutating func begin(_ length: Int) { remaining = length }

    // Framing applies after the headers have gone out. A short response
    // must never borrow bytes from a subsequent response on this socket.
    mutating func consume(_ count: Int) throws {
      guard let remaining else { return }
      guard count <= remaining else { throw Failure(L("Leitura incompleta."), 502) }
      self.remaining = remaining - count
    }
  }
  private var body = ResponseBody()
  var readyForNext: Bool { reusable && sent && body.finished && buffer.isEmpty }
  private var version = ""
  // Accessed serially by this socket's request loop. Never share mutable
  // parsing state from HTTPConditions, or serialize all volumes on a lock.
  private(set) lazy var responseDate = httpDateFormatter()
  let bad = Failure(L("Requisição inválida."), 400)
  init(_ conn: NWConnection) { self.conn = conn }
  // The immutable NSData bridge owns a stable byte pointer, even for a
  // slice. The release block only drops its reference. Never escape a
  // pointer obtained inside Data.withUnsafeBytes.
  private struct ImageOwner: @unchecked Sendable {
    let bytes: NSData
    let ticket: ImageTransfers.Reservation
  }

  static func imageBody(_ data: Data, holding ticket: ImageTransfers.Reservation) -> DispatchData {
    let owner = ImageOwner(bytes: data as NSData, ticket: ticket)
    return DispatchData(
      bytesNoCopy: UnsafeRawBufferPointer(start: owner.bytes.bytes, count: owner.bytes.length),
      deallocator: .custom(nil) { withExtendedLifetime(owner) {} })
  }

  func send(
    _ data: Data, ending: Bool = false, holding ticket: ImageTransfers.Reservation? = nil
  ) async throws {
    try body.consume(data.count)
    #if DEBUG
      testSends += 1
    #endif
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      let context: NWConnection.ContentContext = ending ? .finalMessage : .defaultMessage
      let completion: NWConnection.SendCompletion = .contentProcessed { e in
        if let e { c.resume(throwing: e) } else { c.resume() }
      }
      if let ticket, data.count >= 256 << 10 {
        conn.send(
          content: Self.imageBody(data, holding: ticket), contentContext: context,
          isComplete: true, completion: completion)
      } else {
        conn.send(content: data, contentContext: context, isComplete: true, completion: completion)
      }
    }
  }
  /// During a staged GET we watch for disconnects to cancel upstream
  /// work. That receive might instead return the next request. It must
  /// be the *only* reader, and not lose even one byte of the next header.
  private var lookahead: AsyncThrowingStream<Data, Error>?

  func watchForDisconnect(_ disconnected: @escaping @Sendable () -> Void) {
    if !reusable {
      conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in
        if done || error != nil { disconnected() }
      }
      return
    }
    let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
    lookahead = stream
    conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, done, error in
      if let data, !data.isEmpty {
        continuation.yield(data)
        continuation.finish()
      } else {
        if done || error != nil { disconnected() }
        continuation.finish(throwing: error ?? NWError.posix(.ECONNRESET))
      }
    }
  }

  func receive() async throws {
    if let stream = lookahead {
      lookahead = nil
      var iterator = stream.makeAsyncIterator()
      guard let data = try await iterator.next() else { throw NWError.posix(.ECONNRESET) }
      buffer.append(data)
      return
    }
    let data: Data = try await withCheckedThrowingContinuation { c in
      conn.receive(minimumIncompleteLength: 1, maximumLength: 128 << 10) { data, _, _, error in
        if let data, !data.isEmpty {
          c.resume(returning: data)
        } else {
          c.resume(throwing: error ?? NWError.posix(.ECONNRESET))
        }
      }
    }
    buffer.append(data)
  }
  func line() async throws -> String {
    while true {
      if let r = buffer.range(of: Data([13, 10])) {
        let bytes = buffer[..<r.lowerBound]
        guard bytes.count < 16384, let value = String(validating: bytes, as: UTF8.self)
        else { throw bad }
        buffer.removeSubrange(..<r.upperBound)
        return value
      }
      guard buffer.count < 16384 else { throw bad }
      try await receive()
    }
  }
  private static func tokenByte(_ byte: UInt8) -> Bool {
    switch byte {
    case 48...57, 65...90, 97...122, 33, 35...39, 42, 43, 45, 46, 94...96, 124, 126: true
    default: false
    }
  }

  typealias Request = (method: String, target: String, fields: [String: String])
  func headers() async throws -> Request {
    sent = false
    #if DEBUG
      testStatus = 0
      testSends = 0
    #endif
    body = ResponseBody()
    reusable = false
    method = ""
    version = ""
    let words = try await line().split(separator: " ")
    guard words.count == 3 else { throw bad }
    method = String(words[0])
    version = String(words[2])
    var fields = [String: String]()
    for _ in 0..<128 {
      let text = try await line()
      if text.isEmpty { return (method, String(words[1]), fields) }
      guard let i = text.firstIndex(of: ":") else { throw bad }
      let name = text[..<i]
      guard !name.isEmpty, name.utf8.allSatisfy(Self.tokenByte) else { throw bad }
      let key = name.lowercased()
      let value = text[text.index(after: i)...].trimmingCharacters(in: .whitespaces)
      if let previous = fields[key] {
        switch key {
        case "if-match", "if-none-match":
          guard previous.utf8.count + value.utf8.count + 1 < 16384 else { throw bad }
          fields[key] = previous + "," + value
          continue
        case "host", "authorization", "connection", "upgrade", "expect",
          "content-length", "transfer-encoding", "range", "if-range",
          "if-modified-since", "if-unmodified-since", "if", "destination", "overwrite":
          throw bad
        default: break
        }
      }
      fields[key] = value
    }
    throw bad
  }
  func canReuse(_ fields: [String: String], webDAV: Bool) -> Bool {
    guard fields["transfer-encoding"] == nil, fields["expect"] == nil, fields["upgrade"] == nil
    else { return false }
    if webDAV && method == "PROPFIND" {
      // Re-check after consuming the exact body. No pipelined suffix.
      guard let n = Int(fields["content-length"] ?? "0"), (0...65536).contains(n),
        buffer.count <= n
      else { return false }
    } else {
      guard method == "HEAD" || method == "GET", buffer.isEmpty,
        (fields["content-length"] ?? "0") == "0"
      else { return false }
    }
    let header = fields["connection"]?.lowercased()
    return (version == "HTTP/1.1" && header == nil)
      || ((version == "HTTP/1.1" || version == "HTTP/1.0") && header == "keep-alive")
  }

  /// Parse once, before accepting the request or opening a staging file.
  /// nil length always denotes a chunked body. A bodyless method has size zero.
  struct Body {
    let size: Int64?

    init(_ fields: [String: String], upload: Bool) throws {
      let missing = Failure(L("Tamanho obrigatório."), 411)
      let invalid = Failure(L("Requisição inválida."), 400)
      if upload && fields["content-range"] != nil { throw missing }
      if let encoding = fields["transfer-encoding"] {
        guard encoding.lowercased() == "chunked", fields["content-length"] == nil
        else { throw invalid }
        size = nil
      } else if let text = fields["content-length"] {
        guard text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let count = Int64(text) else {
          throw invalid
        }
        size = count
      } else {
        if upload { throw missing }
        size = 0
      }
    }
  }

  @discardableResult
  func consume(_ body: Body, to file: JournalWriter?) async throws -> Data {
    if file == nil && body.size == 0 { return Data() }
    var hash = SHA256()
    func drain(_ count: Int) async throws {
      var remaining = count
      while remaining > 0 {
        if buffer.isEmpty { try await receive() }
        let n = min(buffer.count, remaining)
        if let file {
          let bytes = buffer.prefix(n)
          hash.update(data: bytes)
          try file.write(contentsOf: bytes)
        }
        buffer.removeFirst(n)
        remaining -= n
      }
    }
    if let size = body.size {
      try await drain(Int(size))
    } else {
      while true {
        guard let n = Int(try await line(), radix: 16), n >= 0 else { throw bad }
        try await drain(n)
        guard try await line().isEmpty else { throw bad }
        if n == 0 { break }
      }
    }
    return file == nil ? Data() : Data(hash.finalize())
  }
  func startListing() async throws {
    #if DEBUG
      testStatus = 207
    #endif
    reusable = false
    sent = true
    try await send(
      Data(
        "HTTP/1.1 207 Multi-Status\r\nConnection: close\r\nTransfer-Encoding: chunked\r\nContent-Type: application/xml; charset=utf-8\r\n\r\n"
          .utf8))
  }
  func chunk(_ xml: String) async throws {
    var payload = Data((String(xml.utf8.count, radix: 16) + "\r\n").utf8)
    payload.append(contentsOf: xml.utf8)
    payload.append(contentsOf: [13, 10])
    try await send(payload)
  }
  /// A WebDAVFS writer can still be sending when a save is refused.
  /// Send the final status before reading anything else, then keep the
  /// receive half open. Cancelling with bytes in flight can leave the Mac
  /// stuck in fsync even though the remote was never modified (RFC 9112 §9.6).
  func refuse(_ status: Int, unfinished: Body?, connections: LoopbackConnections) async throws {
    reusable = false
    try await respond(status)
    guard let unfinished, connections.watchInput(conn) else { return }
    // Only an authenticated native PUT can get here. Never parse a second
    // request or write any remaining bytes to the journal. A stopped client
    // has the same deadline as a stalled header. Both fixed and chunked
    // senders must make substantial progress to extend it. A header-only
    // send or a slow trickle cannot keep this client alive indefinitely.
    var remaining = unfinished.size
    var credit = 1 << 20
    while true {
      if let left = remaining {
        guard left > buffer.count else { return }
        remaining = left - Int64(buffer.count)
      }
      credit -= buffer.count
      if credit <= 0 {
        guard connections.watchInput(conn) else { return }
        credit = 1 << 20
      }
      buffer.removeAll(keepingCapacity: true)
      do { try await receive() } catch { return }
    }
  }

  func respond(
    _ code: Int, _ headers: [String: String] = [:], _ data: Data = Data(), length: Int? = nil
  ) async throws {
    #if DEBUG
      testStatus = code
    #endif
    let reason =
      [
        200: "OK", 201: "Created", 204: "No Content", 206: "Partial Content", 207: "Multi-Status",
        304: "Not Modified", 400: "Bad Request", 404: "Not Found",
        412: "Precondition Failed", 416: "Range Not Satisfiable", 423: "Locked",
        424: "Failed Dependency", 507: "Insufficient Storage",
      ][code] ?? "Error"
    let missingProperty = method == "PROPFIND" && code == 404 && data.isEmpty && length == nil
    reusable = reusable && buffer.isEmpty && ((200...299).contains(code) || missingProperty)
    let persistence =
      reusable
      ? "keep-alive\r\nKeep-Alive: timeout=\(LoopbackConnections.idleSeconds)" : "close"
    var head = "HTTP/1.1 \(code) \(reason)\r\nConnection: \(persistence)\r\n"
    if code != 204 && code != 304 { head += "Content-Length: \(length ?? data.count)\r\n" }
    for (key, value) in headers where value.rangeOfCharacter(from: .controlCharacters) == nil {
      head += "\(key): \(value)\r\n"
    }
    sent = true
    try await send(
      Data((head + "\r\n").utf8) + data,
      ending: !reusable && (method == "HEAD" || (method == "PUT" && code >= 400)))
    if reusable { body.begin(method == "HEAD" ? 0 : (length ?? data.count) - data.count) }
  }
}
