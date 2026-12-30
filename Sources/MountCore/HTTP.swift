import CryptoKit
import Foundation
import Network

/// Stream bodies directly. Only validated, bodyless disk-image requests opt into reuse.
final class HTTP {
  let conn: NWConnection
  var buffer = Data(), sent = false, method = ""
  var reusable = false
  private var version = ""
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
  func receive() async throws {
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

  func headers() async throws -> (method: String, target: String, fields: [String: String]) {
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
        case "host", "content-length", "transfer-encoding", "range", "if-range",
          "if-modified-since", "if-unmodified-since", "if", "destination", "overwrite":
          throw bad
        default: break
        }
      }
      fields[key] = value
    }
    throw bad
  }
  func canReuse(_ fields: [String: String]) -> Bool {
    guard method == "HEAD" || method == "GET", fields["transfer-encoding"] == nil,
      fields["expect"] == nil, fields["upgrade"] == nil, (fields["content-length"] ?? "0") == "0"
    else { return false }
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
  func respond(
    _ code: Int, _ headers: [String: String] = [:], _ data: Data = Data(), length: Int? = nil
  ) async throws {
    let reason =
      [
        200: "OK", 201: "Created", 204: "No Content", 206: "Partial Content", 207: "Multi-Status",
        304: "Not Modified", 400: "Bad Request", 404: "Not Found",
        412: "Precondition Failed", 416: "Range Not Satisfiable", 423: "Locked",
        424: "Failed Dependency", 507: "Insufficient Storage"
      ][code] ?? "Error"
    let persistence = reusable && (200...299).contains(code)
      ? "keep-alive\r\nKeep-Alive: timeout=\(ImageConnections.idleSeconds)" : "close"
    var head = "HTTP/1.1 \(code) \(reason)\r\nConnection: \(persistence)\r\n"
    if code != 204 && code != 304 { head += "Content-Length: \(length ?? data.count)\r\n" }
    for (key, value) in headers where value.rangeOfCharacter(from: .controlCharacters) == nil {
      head += "\(key): \(value)\r\n"
    }
    sent = true
    try await send(
      Data((head + "\r\n").utf8) + data, ending: method == "HEAD" && !reusable)
  }
}
