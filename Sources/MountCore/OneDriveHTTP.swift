import CMount
import CryptoKit
import Foundation

enum OneDriveAPI: Sendable {
  case microsoft
  #if DEBUG
    case loopback(UInt16)
  #endif

  fileprivate func address(_ endpoint: OneDriveHTTP.Endpoint) -> String {
    #if DEBUG
      if case .loopback(let port) = self {
        let base = "http://127.0.0.1:\(port)"
        switch endpoint {
        case .consent: return base + "/token"
        case .graph(let path, _): return base + "/graph" + path
        case .transfer(let link):
          return base + "/bytes" + String(link.address.dropFirst(8).drop(while: { $0 != "/" }))
        }
      }
    #endif
    switch endpoint {
    case .consent: return "https://login.microsoftonline.com/common/oauth2/v2.0/token"
    case .graph(let path, _): return "https://graph.microsoft.com/v1.0" + path
    case .transfer(let link): return link.address
    }
  }
}

/// A fresh upload channel cannot inherit redirects, credentials or a
/// retry on a stale connection. Verification reads stream into SHA-256.
/// This non-Sendable client lives inside exactly one synchronous worker job.
final class OneDriveHTTP {
  fileprivate enum Endpoint {
    case consent
    case graph(String, String)
    case transfer(OneDriveLink)
  }

  private final class Digest {
    var hash = SHA256()
    let meter: OneDriveProgress?
    init(_ meter: OneDriveProgress?) { self.meter = meter }
  }

  struct Reply {
    let status: Int
    let body: Data
    fileprivate let redirect: String?

    func require(_ expected: Int = 200) throws -> Data {
      switch status {
      case expected: return body
      case 401: throw OneDriveIssue.expired
      case 403: throw OneDriveIssue.denied
      case 429:
        throw Failure(L("O OneDrive limitou as consultas. Aguarde e tente novamente."), 429)
      default: throw OneDriveIssue.invalid
      }
    }

    var errorCode: String? {
      struct Detail: Decodable { let code: String }
      struct Refusal: Decodable { let error: Detail }
      return (try? JSONDecoder().decode(Refusal.self, from: body))?.error.code
    }
  }

  let api: OneDriveAPI
  let control: DownloadControl
  let bandwidth: Int
  private let graphReader: OpaquePointer?
  private let meter: OneDriveProgress?

  init(api: OneDriveAPI, control: DownloadControl, bandwidth: Int, copy: OneDriveProgress? = nil) {
    self.api = api
    self.control = control
    self.bandwidth = bandwidth
    meter = copy
    graphReader = copy == nil ? nil : channel_create()
  }

  deinit {
    if let graphReader { channel_free(graphReader) }
  }

  func grant(_ fields: [(String, String)]) throws -> Data {
    let form = fields.map { escape($0.0) + "=" + escape($0.1) }.joined(separator: "&")
    return try request(.consent, body: Data(form.utf8)).require()
  }

  func graph(_ path: String, bearer: String, json: Data? = nil) throws -> Reply {
    guard path.hasPrefix("/"), !path.contains("#") else { throw OneDriveIssue.invalid }
    return try request(.graph(path, bearer), body: json)
  }

  func send(_ snapshot: UploadSnapshot, range: Range<Int64>, to link: OneDriveLink) throws -> Reply
  {
    guard range.lowerBound >= 0, range.upperBound <= snapshot.size, !range.isEmpty else {
      throw OneDriveIssue.invalid
    }
    return try request(.transfer(link), upload: (snapshot, range))
  }

  func download(
    _ path: String, in folder: OneDriveDirectory, bearer: String,
    size: Int64
  ) throws -> Data {
    meter?.startReading()
    let reply = try graph(path, bearer: bearer)
    _ = try reply.require(302)
    guard let raw = reply.redirect else { throw OneDriveIssue.invalid }
    let link = try OneDriveLink(raw, in: folder)
    return try request(.transfer(link), verifying: size).require()
  }

  private func request(
    _ route: Endpoint, body: Data? = nil,
    upload: (UploadSnapshot, Range<Int64>)? = nil,
    verifying size: Int64? = nil
  ) throws -> Reply {
    try control.checkCancelled()
    guard bandwidth >= 0, bandwidth <= Int.max / 1024 else { throw OneDriveIssue.unavailable }
    // Only metadata GETs on graph.microsoft.com may reuse a connection.
    // Consent (including approot), writes and signed URLs always start fresh.
    let channel: OpaquePointer
    if case .graph = route, body == nil, let graphReader {
      channel = graphReader
    } else {
      guard let fresh = channel_create() else { throw OneDriveIssue.unavailable }
      channel = fresh
    }
    defer { if channel != graphReader { channel_free(channel) } }
    let rate: Int64 = size != nil || upload != nil ? Int64(bandwidth) * 1024 : 0
    channel_config(channel, api.address(route), "", "", "", "", "", 0, rate)
    channel_header(channel, "User-Agent: Mountly/1.0")
    channel_header(channel, "Accept-Encoding: identity")
    switch route {
    case .consent:
      channel_header(channel, "Content-Type: application/x-www-form-urlencoded")
    case .graph(_, let bearer):
      channel_header(channel, "Authorization: Bearer " + bearer)
      if body == nil { channel_header(channel, "Cache-Control: no-cache") }
      if body != nil { channel_header(channel, "Content-Type: application/json") }
    case .transfer:
      if let (file, range) = upload {
        channel_header(channel, "Content-Type: application/octet-stream")
        channel_header(channel, "Expect:")
        channel_header(
          channel, "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(file.size)")
      }
    }
    if let body {
      guard !body.isEmpty else { throw OneDriveIssue.invalid }
      body.withUnsafeBytes { channel_post_body(channel, $0.baseAddress, $0.count) }
    }
    if let upload, let meter {
      meter.sending(upload.1.lowerBound)
      channel_progress(
        channel,
        { context, sent in
          guard let context else { return }
          Unmanaged<OneDriveProgress>.fromOpaque(context).takeUnretainedValue().sending(sent)
        }, Unmanaged.passUnretained(meter).toOpaque())
    }
    defer { if upload != nil { channel_progress(channel, nil, nil) } }
    let digest = size == nil ? nil : Digest(meter)
    if let digest {
      channel_reader(
        channel,
        { context, data, count in
          // The C transport uses an empty callback to check for cancellation
          // before its first byte and while the connection is idle.
          guard let context else { return 0 }
          let value = Unmanaged<Digest>.fromOpaque(context).takeUnretainedValue()
          if count == 0 {
            if Task.isCancelled { return 0 }
            value.meter?.readBytes(0)
            return 1
          }
          guard let data else { return 0 }
          value.hash.update(bufferPointer: UnsafeRawBufferPointer(start: data, count: count))
          value.meter?.readBytes(count)
          return 1
        }, Unmanaged.passUnretained(digest).toOpaque(), -1)
    }

    var status = 0
    var count = 0
    var mapped = 0
    var pointer: UnsafeMutablePointer<UInt8>?
    let limit = size.map { Int(clamping: $0) } ?? (128 << 10)
    let method = upload != nil ? "PUT" : body == nil ? "GET" : "POST"
    defer { withExtendedLifetime((digest, upload, meter)) {} }
    let code = ReadWaiters.run(channel, session: nil, control: control) {
      channel_run(
        channel, method, "", upload?.0.descriptor ?? -1, 0, 0, 0,
        upload?.1.lowerBound ?? 0, Int64(upload?.1.count ?? 0),
        limit, &status, &pointer, &count, &mapped)
    }
    let data = Remote.takeResponse(pointer, count: count, mappingLength: mapped)
    try control.checkCancelled()
    guard code == 0 else { throw OneDriveIssue.unavailable }
    guard channel_no_content_range(channel) != 0, channel_identity_coding(channel) != 0,
      count <= limit
    else { throw OneDriveIssue.invalid }
    if let digest {
      guard status == 200, count == limit else { throw OneDriveIssue.invalid }
      return Reply(status: status, body: Data(digest.hash.finalize()), redirect: nil)
    }
    if let upload, (200..<300).contains(status) {
      guard channel_last_metrics(channel).uploaded == upload.1.count else {
        throw OneDriveIssue.invalid
      }
    }
    var location: String?
    if status == 302, let field = channel_unique_header(channel, "Location"),
      strnlen(field, 16385) <= 16384
    {
      location = String(validatingCString: field)
    }
    return Reply(status: status, body: data, redirect: location)
  }
}
