import Foundation

enum GoogleDriveAPI: Sendable {
  case google
  #if DEBUG
    case loopback(UInt16)
  #endif

  fileprivate static let origin = "https://www.googleapis.com"
  fileprivate func address(_ path: String) -> String {
    #if DEBUG
      if case .loopback(let port) = self { return "http://127.0.0.1:\(port)" + path }
    #endif
    return Self.origin + path
  }
}

/// Keep the opaque query intact, including its order and original escapes.
/// A session URL is a temporary write capability. Never log it, persist it,
/// send a bearer with it, or let it select a different host, path or verb.
struct GoogleDriveUpload: CustomStringConvertible, CustomDebugStringConvertible {
  fileprivate static let path = "/upload/drive/v3/files"
  fileprivate let target: String
  var description: String { "GoogleDriveUpload" }
  var debugDescription: String { description }

  init(_ address: String) throws {
    guard address.utf8.count <= 16384, address.utf8.allSatisfy({ 33...126 ~= $0 }),
      address.hasPrefix(GoogleDriveAPI.origin + Self.path + "?"),
      let url = URLComponents(string: address, encodingInvalidCharacters: false),
      url.fragment == nil, let items = url.queryItems, (2...3).contains(items.count)
    else { throw GoogleDriveIssue.invalid }
    var values: [String: String] = [:]
    for item in items {
      guard values[item.name] == nil, let value = item.value else { throw GoogleDriveIssue.invalid }
      values[item.name] = value
    }
    guard values["uploadType"] == "resumable", let id = values["upload_id"],
      (8...12288).contains(id.utf8.count), id.wholeMatch(of: /[-._~a-zA-Z0-9]+=*/) != nil,
      values.count == 2 || values["fields"] == GoogleDriveVersion.fields
    else { throw GoogleDriveIssue.invalid }
    target = String(address.dropFirst(GoogleDriveAPI.origin.count))
  }
}

final class GoogleDriveHTTP {
  private let api: GoogleDriveAPI
  private let grant: GoogleDriveGrant
  private let http: CloudCopyHTTP<GoogleDriveIssue>

  init(
    api: GoogleDriveAPI, grant: GoogleDriveGrant, control: DownloadControl,
    bandwidth: Int, meter: CloudCopyProgress?
  ) {
    self.api = api
    self.grant = grant
    http = CloudCopyHTTP(control: control, bandwidth: bandwidth, meter: meter)
  }

  func reserve() throws -> GoogleDriveID {
    try grant.check()
    let path = "/drive/v3/files/generateIds?count=1&space=drive&type=files"
    return try GoogleDriveID(http.request(api.address(path), .metadata(grant.bearer)).require())
  }

  func start(_ item: GoogleDriveAddition) throws -> GoogleDriveUpload {
    struct Metadata: Encodable {
      let id, name: String
      let mimeType = "application/octet-stream"
    }
    // Omitting parents on files.create places the file directly in My Drive.
    let json = try JSONEncoder().encode(Metadata(id: item.file.value, name: item.name))
    let path =
      GoogleDriveUpload.path + "?uploadType=resumable&fields=" + escape(GoogleDriveVersion.fields)
    try grant.check()
    let reply = try http.request(
      api.address(path), .create(grant.bearer, json, uploadSize: item.size))
    guard try reply.require().isEmpty, let url = reply.location else {
      throw GoogleDriveIssue.invalid
    }
    return try GoogleDriveUpload(url)
  }

  func append(_ snapshot: UploadSnapshot, _ range: Range<Int64>, to session: GoogleDriveUpload)
    throws
  {
    guard range.upperBound < snapshot.size, range.count % (256 << 10) == 0
    else { throw GoogleDriveIssue.invalid }
    try grant.check()
    let reply = try http.request(api.address(session.target), .part(snapshot, range))
    guard try reply.require(308).isEmpty, reply.acceptedRange == "bytes=0-\(range.upperBound - 1)"
    else { throw GoogleDriveIssue.invalid }
  }

  func finish(_ snapshot: UploadSnapshot, from offset: Int64, to session: GoogleDriveUpload) throws
    -> Data
  {
    try grant.check()
    let reply = try http.request(
      api.address(session.target), .part(snapshot, offset..<snapshot.size))
    return try reply.require(reply.status == 201 ? 201 : 200)
  }

  func version(_ item: GoogleDriveAddition) throws -> GoogleDriveVersion? {
    let path = "/drive/v3/files/" + item.file.value + "?fields=" + escape(GoogleDriveVersion.fields)
    try grant.check()
    let reply = try http.request(api.address(path), .metadata(grant.bearer))
    if reply.status == 404 { return nil }
    return try item.version(reply.require())
  }

  func digest(_ item: GoogleDriveAddition) throws -> Data {
    try grant.check()
    http.startReading()
    let path = "/drive/v3/files/" + item.file.value + "?alt=media"
    return try http.request(api.address(path), .download(item.size, bearer: grant.bearer)).require()
  }
}
