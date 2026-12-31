import CMount
import CryptoKit
import Foundation

protocol CloudCopyService {
  static var invalid: Failure { get }
  static var unavailable: Failure { get }
  static func refusal(_ status: Int) -> Failure
}

private final class CloudResponseDigest {
  var hash = SHA256()
  let meter: CloudCopyProgress?
  init(_ meter: CloudCopyProgress?) { self.meter = meter }
}

/// One synchronous worker owns this transport. Only authenticated metadata
/// GETs for the same provider can share a connection within the job. All
/// other requests use fresh handles, including grants and signed transfers.
final class CloudCopyHTTP<Service: CloudCopyService> {
  enum Request {
    case metadata(String)
    case form(Data)
    case create(String, Data, uploadSize: Int64?)
    case part(UploadSnapshot, Range<Int64>)
    case download(Int64, bearer: String?)
  }

  struct Reply {
    let status: Int
    let body: Data
    let location: String?
    let acceptedRange: String?

    func require(_ expected: Int = 200) throws -> Data {
      guard status == expected else { throw Service.refusal(status) }
      return body
    }
  }

  private let control: DownloadControl
  private let bandwidth: Int
  private let metadataReader: OpaquePointer?
  private let meter: CloudCopyProgress?

  init(control: DownloadControl, bandwidth: Int, meter: CloudCopyProgress?) {
    self.control = control
    self.bandwidth = bandwidth
    self.meter = meter
    metadataReader = meter == nil ? nil : channel_create()
  }

  deinit {
    if let metadataReader { channel_free(metadataReader) }
  }

  func startReading() { meter?.startReading() }

  func request(_ url: String, _ action: Request) throws -> Reply {
    try control.checkCancelled()
    guard bandwidth >= 0, bandwidth <= Int.max / 1024 else { throw Service.unavailable }
    let channel: OpaquePointer
    if case .metadata = action, let metadataReader {
      channel = metadataReader
    } else {
      guard let fresh = channel_create() else { throw Service.unavailable }
      channel = fresh
    }
    defer { if channel != metadataReader { channel_free(channel) } }
    var upload: (UploadSnapshot, Range<Int64>)?
    var size: Int64?
    let rate = Int64(bandwidth) * 1024
    func configure(_ rate: Int64, bearer: String? = nil) {
      channel_config(channel, url, "", "", "", "", "", 0, rate)
      channel_header(channel, "User-Agent: Mountly/1.0")
      channel_header(channel, "Accept-Encoding: identity")
      if let bearer { channel_header(channel, "Authorization: Bearer " + bearer) }
    }
    func post(_ body: Data) throws {
      guard !body.isEmpty else { throw Service.invalid }
      body.withUnsafeBytes { channel_post_body(channel, $0.baseAddress, $0.count) }
    }
    let method: String
    switch action {
    case .metadata(let bearer):
      method = "GET"
      configure(0, bearer: bearer)
      channel_header(channel, "Cache-Control: no-cache")
    case .form(let body):
      method = "POST"
      configure(0)
      channel_header(channel, "Content-Type: application/x-www-form-urlencoded")
      try post(body)
    case .create(let bearer, let body, let bytes):
      method = "POST"
      configure(0, bearer: bearer)
      channel_header(channel, "Content-Type: application/json")
      if let bytes {
        guard bytes > 0 else { throw Service.invalid }
        channel_header(channel, "X-Upload-Content-Type: application/octet-stream")
        channel_header(channel, "X-Upload-Content-Length: \(bytes)")
      }
      try post(body)
    case .part(let file, let range):
      guard range.lowerBound >= 0, range.upperBound <= file.size, !range.isEmpty
      else { throw Service.invalid }
      upload = (file, range)
      method = "PUT"
      configure(rate)
      channel_header(channel, "Content-Type: application/octet-stream")
      channel_header(channel, "Expect:")
      channel_header(
        channel, "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(file.size)")
    case .download(let bytes, let bearer):
      guard bytes > 0 else { throw Service.invalid }
      size = bytes
      method = "GET"
      configure(rate, bearer: bearer)
      channel_header(channel, "Cache-Control: no-cache")
    }
    if let upload, let meter {
      meter.sending(upload.1.lowerBound)
      channel_progress(
        channel,
        { context, sent in
          guard let context else { return }
          Unmanaged<CloudCopyProgress>.fromOpaque(context).takeUnretainedValue().sending(sent)
        }, Unmanaged.passUnretained(meter).toOpaque())
    }
    defer { if upload != nil { channel_progress(channel, nil, nil) } }
    let digest = size == nil ? nil : CloudResponseDigest(meter)
    if let digest {
      channel_reader(
        channel,
        { context, data, count in
          // The C transport uses an empty callback to check for cancellation
          // before its first byte and while the connection is idle.
          guard let context else { return 0 }
          let value = Unmanaged<CloudResponseDigest>.fromOpaque(context).takeUnretainedValue()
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
    defer { withExtendedLifetime((digest, upload, meter)) {} }
    let code = ReadWaiters.run(channel, session: nil, control: control) {
      channel_run(
        channel, method, "", upload?.0.descriptor ?? -1, 0, 0, 0,
        upload?.1.lowerBound ?? 0, Int64(upload?.1.count ?? 0),
        limit, &status, &pointer, &count, &mapped)
    }
    let data = Remote.takeResponse(pointer, count: count, mappingLength: mapped)
    try control.checkCancelled()
    guard code == 0 else { throw Service.unavailable }
    guard channel_no_content_range(channel) != 0, channel_identity_coding(channel) != 0,
      count <= limit
    else { throw Service.invalid }
    if let digest {
      guard status == 200, count == limit else { throw Service.invalid }
      return Reply(
        status: status, body: Data(digest.hash.finalize()), location: nil, acceptedRange: nil)
    }
    if let upload, (200..<300).contains(status) || status == 308 {
      guard channel_last_metrics(channel).uploaded == upload.1.count else {
        throw Service.invalid
      }
    }
    func header(_ name: String) -> String? {
      guard let field = channel_unique_header(channel, name),
        strnlen(field, 16385) <= 16384
      else { return nil }
      return String(validatingCString: field)
    }
    return Reply(
      status: status, body: data,
      location: status == 302 || status == 200 ? header("Location") : nil,
      // A redirect is never an acknowledgement, even with a Range field.
      acceptedRange: status == 308 && channel_lacks_header(channel, "Location") != 0
        ? header("Range") : nil)
  }
}
