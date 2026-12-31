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
        case .graph(let path): return base + "/graph" + path
        case .transfer(let link):
          return base + "/bytes" + String(link.address.dropFirst(8).drop(while: { $0 != "/" }))
        }
      }
    #endif
    switch endpoint {
    case .consent: return "https://login.microsoftonline.com/common/oauth2/v2.0/token"
    case .graph(let path): return "https://graph.microsoft.com/v1.0" + path
    case .transfer(let link): return link.address
    }
  }
}

extension OneDriveIssue: CloudCopyService {
  static func refusal(_ status: Int) -> Failure {
    switch status {
    case 401: return expired
    case 403: return denied
    case 429:
      return Failure(L("O OneDrive limitou as consultas. Aguarde e tente novamente."), 429)
    default: return invalid
    }
  }
}

extension CloudCopyHTTP.Reply where Service == OneDriveIssue {
  private struct Refusal: Decodable {
    struct Detail: Decodable { let code: String }
    let error: Detail
  }

  var errorCode: String? {
    return (try? JSONDecoder().decode(Refusal.self, from: body))?.error.code
  }
}

/// Only Graph requests carry the bearer. Graph's signed transfer
/// addresses must pass OneDriveLink validation before reaching the wire.
final class OneDriveHTTP {
  fileprivate enum Endpoint {
    case consent
    case graph(String)
    case transfer(OneDriveLink)
  }

  typealias Reply = CloudCopyHTTP<OneDriveIssue>.Reply
  private let api: OneDriveAPI
  private let http: CloudCopyHTTP<OneDriveIssue>

  init(api: OneDriveAPI, control: DownloadControl, bandwidth: Int, copy: CloudCopyProgress? = nil) {
    self.api = api
    http = CloudCopyHTTP(control: control, bandwidth: bandwidth, meter: copy)
  }

  func grant(_ fields: [(String, String)]) throws -> Data {
    let form = fields.map { escape($0.0) + "=" + escape($0.1) }.joined(separator: "&")
    return try http.request(api.address(.consent), .form(Data(form.utf8))).require()
  }

  func graph(_ path: String, bearer: String, json: Data? = nil) throws -> Reply {
    guard path.hasPrefix("/"), !path.contains("#") else { throw OneDriveIssue.invalid }
    let target = api.address(.graph(path))
    if let json { return try http.request(target, .create(bearer, json, uploadSize: nil)) }
    return try http.request(target, .metadata(bearer))
  }

  func send(_ snapshot: UploadSnapshot, range: Range<Int64>, to link: OneDriveLink) throws -> Reply
  {
    try http.request(api.address(.transfer(link)), .part(snapshot, range))
  }

  func download(
    _ path: String, in folder: OneDriveDirectory, bearer: String,
    size: Int64
  ) throws -> Data {
    http.startReading()
    let reply = try graph(path, bearer: bearer)
    _ = try reply.require(302)
    guard let raw = reply.location else { throw OneDriveIssue.invalid }
    let link = try OneDriveLink(raw, in: folder)
    return try http.request(api.address(.transfer(link)), .download(size, bearer: nil)).require()
  }
}
