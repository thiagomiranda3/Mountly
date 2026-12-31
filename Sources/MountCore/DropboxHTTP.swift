import CMount
import Foundation

/// No URL from a response, profile or redirect ever receives credentials.
enum DropboxAPI: Sendable {
  case service
  #if DEBUG
    case loopback(UInt16)
  #endif

  enum Route: String {
    case token = "/oauth2/token"
    case identity = "/2/users/get_current_account"
    case list = "/2/files/list_folder"
    case next = "/2/files/list_folder/continue"
    case revoke = "/2/auth/token/revoke"
    case download = "/2/files/download"
    case metadata = "/2/files/get_metadata"
    case upload = "/2/files/upload"
    case start = "/2/files/upload_session/start"
    case append = "/2/files/upload_session/append_v2"
    case finish = "/2/files/upload_session/finish"
    var writing: Bool {
      switch self {
      case .upload, .start, .append, .finish: true
      default: false
      }
    }

    var limit: Int {
      switch self {
      case .list, .next: 8 << 20
      default: 64 << 10
      }
    }
  }

  func address(_ route: Route) -> String {
    #if DEBUG
      if case .loopback(let port) = self { return "http://127.0.0.1:\(port)" + route.rawValue }
    #endif
    let service = route == .download || route.writing ? "content" : "api"
    return "https://\(service).dropboxapi.com" + route.rawValue
  }
}

/// Owned by a single operation on a worker queue. A listing can reuse the
/// connection across pages. Idle teardown is owned by the volume.
final class DropboxHTTP {
  static var invalid: Failure { Failure(L("Resposta incompleta ou inesperada do Dropbox."), 502) }
  static var changed: Failure {
    Failure(L("A versão recebida do Dropbox não confere. Atualize a pasta."), 412)
  }
  static var needsLogin: Failure {
    Failure(L("O acesso ao Dropbox expirou ou foi revogado. Entre novamente."), 401)
  }
  static var denied: Failure {
    Failure(
      L("O Dropbox recusou o acesso. Confira a conta e as permissões de leitura do aplicativo."),
      403)
  }
  static var failed: Failure {
    Failure(
      L("Não foi possível concluir a consulta ao Dropbox. Confira a rede e tente novamente."), 502,
      interrupted: true)
  }

  private let channel: OpaquePointer
  private let api: DropboxAPI
  private var session: Storage.ReadSession?
  private let pipe: ReadPipe?
  private let bandwidth: Int64
  private let control: DownloadControl?
  private let meter: CloudCopyProgress?

  init(
    _ api: DropboxAPI, session: Storage.ReadSession? = nil, pipe: ReadPipe? = nil,
    bandwidth: Int = 0, control: DownloadControl? = nil, meter: CloudCopyProgress? = nil
  ) throws {
    guard bandwidth >= 0, bandwidth <= Int.max / 1024, let channel = channel_create() else {
      throw Self.failed
    }
    self.channel = channel
    self.api = api
    self.session = session
    self.pipe = pipe
    self.bandwidth = Int64(bandwidth) * 1024
    self.control = control
    self.meter = meter
  }
  deinit { channel_free(channel) }

  /// The read generation owns its storage. Never keep it in an idle channel.
  func withSession<T>(_ session: Storage.ReadSession?, _ operation: (DropboxHTTP) throws -> T)
    throws -> T
  {
    self.session = session
    defer { self.session = nil }
    try check()
    let value = try operation(self)
    try check()
    return value
  }

  func check() throws {
    try Task.checkCancellation()
    try session?.check()
    try control?.checkCancelled()
    if pipe?.active == false { throw CancellationError() }
  }

  func get(_ route: DropboxAPI.Route, bearer: String, body: Data = Data("null".utf8)) throws -> Data
  {
    guard route != .download && !route.writing && route != .token else { throw Self.invalid }
    return try send(route, bearer: bearer, body: body)
  }

  func grant(_ fields: [(String, String)]) throws -> Data {
    let form = fields.map { escape($0.0) + "=" + escape($0.1) }.joined(separator: "&")
    return try send(.token, body: Data(form.utf8))
  }

  func download(_ entry: Entry, range: Range<Int64>, bearer: String) throws -> Data {
    let transfer = try DropboxDownload(channel: channel, entry: entry, range: range, output: pipe)
    return try send(.download, bearer: bearer, transfer: transfer)
  }

  func post(_ request: DropboxAddition.Request, snapshot: UploadSnapshot, bearer: String) throws
    -> Data
  {
    guard pipe == nil, session == nil, request.route.writing, request.range.lowerBound >= 0,
      request.range.upperBound <= snapshot.size,
      request.range.count <= CloudCopySource.dropboxDirectLimit
    else { throw Self.invalid }
    switch request.route {
    case .upload: guard request.range == 0..<snapshot.size else { throw Self.invalid }
    case .start, .append: guard !request.range.isEmpty else { throw Self.invalid }
    case .finish: guard request.range.isEmpty else { throw Self.invalid }
    default: throw Self.invalid
    }
    return try send(request.route, bearer: bearer, upload: (request, snapshot))
  }

  func verify(_ entry: Entry, bearer: String) throws {
    let transfer = try DropboxDownload(
      channel: channel, entry: entry, range: 0..<entry.size, output: nil, verifyOnly: true,
      meter: meter)
    _ = try send(.download, bearer: bearer, transfer: transfer)
  }

  private func send(
    _ route: DropboxAPI.Route, bearer: String? = nil, body: Data? = nil,
    transfer: DropboxDownload? = nil, upload: (DropboxAddition.Request, UploadSnapshot)? = nil
  ) throws -> Data {
    try check()
    let dataRequest = route == .download
    guard dataRequest == (transfer != nil), route.writing == (upload != nil),
      (dataRequest || upload != nil) == (body == nil),
      (route == .token) == (bearer == nil)
    else { throw Self.invalid }
    channel_config(
      channel, api.address(route), "", "", "", "", "", 0,
      (dataRequest || upload != nil) ? bandwidth : 0)
    channel_header(channel, "User-Agent: Mountly/1.0")
    channel_header(channel, "Accept-Encoding: identity")
    if let bearer { channel_header(channel, "Authorization: Bearer " + bearer) }
    if let body {
      channel_header(
        channel,
        route == .token
          ? "Content-Type: application/x-www-form-urlencoded" : "Content-Type: application/json")
      body.withUnsafeBytes { channel_post_body(channel, $0.baseAddress, $0.count) }
    }
    if let (request, _) = upload {
      channel_header(channel, "Content-Type: application/octet-stream")
      channel_header(channel, "Dropbox-API-Arg: " + request.header)
      channel_header(channel, "Expect:")
      if route == .finish {
        // The session was closed by the last append. Never pass the
        // descriptor: a zero count on the file path means the entire file.
        channel_header(channel, "Content-Length: 0")
      } else {
        meter?.reportUpload(on: channel, from: request.range.lowerBound)
      }
    }
    defer { if upload != nil { channel_progress(channel, nil, nil) } }
    transfer?.prepare()
    let range = transfer?.range ?? 0..<0
    let limit = transfer == nil ? route.limit : range.count
    var status = 0
    var count = 0
    var mappingLength = 0
    var pointer: UnsafeMutablePointer<UInt8>?
    if session == nil && pipe == nil && control == nil {
      channel_stop_when(channel, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }
    defer { withExtendedLifetime((self, transfer, upload)) {} }
    let code = ReadWaiters.run(channel, session: session, control: control, pipe: pipe) {
      channel_run(
        channel, "POST", "", route == .finish ? -1 : upload?.1.descriptor ?? -1,
        range.lowerBound, Int64(range.count), 0, upload?.0.range.lowerBound ?? 0,
        Int64(upload?.0.range.count ?? 0), limit,
        &status, &pointer, &count, &mappingLength)
    }
    let data = Remote.takeResponse(pointer, count: count, mappingLength: mappingLength)
    try check()
    if transfer?.rejected == true { throw Self.changed }
    if route.writing {
      // Only an intact acknowledgement can establish a refusal. An
      // intermediary may have replaced or truncated the response after
      // publication. Preserve the attempt and never replay that POST.
      guard code == 0, channel_no_content_range(channel) != 0,
        channel_identity_coding(channel) != 0, count <= route.limit
      else { throw Self.invalid }
    }
    if status == 401 { throw Self.needsLogin }
    if status == 403 { throw Self.denied }
    if status == 429 {
      throw Failure(L("O Dropbox limitou as consultas. Aguarde e tente novamente."), 429)
    }
    if status == 409 && code == 0 && (route == .metadata || route == .upload || route == .finish) {
      guard channel_no_content_range(channel) != 0, channel_identity_coding(channel) != 0,
        count <= route.limit
      else { throw Self.invalid }
      throw DropboxCopyRefusal(data)
    }
    if status == 409 || status == 416 { throw Self.changed }
    if status == 400 && route == .token {
      struct Refusal: Decodable { let error: String }
      if (try? JSONDecoder().decode(Refusal.self, from: data))?.error == "invalid_grant" {
        throw Self.needsLogin
      }
      throw Self.denied
    }
    guard code == 0 else { throw Self.failed }
    guard status == 200 || (dataRequest && status == 206) else { throw Self.invalid }
    // A peer can finish the response while curl is still streaming the
    // request. Identical bytes at the path do not establish who wrote them.
    if let (request, _) = upload {
      guard channel_last_metrics(channel).uploaded == request.range.count else {
        throw Self.invalid
      }
    }
    if let transfer {
      try transfer.verify(data, count: count)
    } else {
      guard channel_no_content_range(channel) != 0, channel_identity_coding(channel) != 0,
        count <= route.limit
      else { throw Self.invalid }
    }
    return data
  }
}
