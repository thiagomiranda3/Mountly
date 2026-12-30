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
    let service = route == .download ? "content" : "api"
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

  init(
    _ api: DropboxAPI, session: Storage.ReadSession? = nil, pipe: ReadPipe? = nil,
    bandwidth: Int = 0
  ) throws {
    guard bandwidth >= 0, bandwidth <= Int.max / 1024, let channel = channel_create() else {
      throw Self.failed
    }
    self.channel = channel
    self.api = api
    self.session = session
    self.pipe = pipe
    self.bandwidth = Int64(bandwidth) * 1024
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
    if pipe?.active == false { throw CancellationError() }
  }

  func get(_ route: DropboxAPI.Route, bearer: String, body: Data = Data("null".utf8)) throws -> Data
  {
    guard route != .download && route != .token else { throw Self.invalid }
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

  private func send(
    _ route: DropboxAPI.Route, bearer: String? = nil, body: Data? = nil,
    transfer: DropboxDownload? = nil
  ) throws -> Data {
    try check()
    let dataRequest = route == .download
    guard dataRequest == (transfer != nil), dataRequest == (body == nil),
      (route == .token) == (bearer == nil)
    else { throw Self.invalid }
    channel_config(channel, api.address(route), "", "", "", "", "", 0, dataRequest ? bandwidth : 0)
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
    transfer?.prepare()
    let range = transfer?.range ?? 0..<0
    let limit = transfer == nil ? route.limit : range.count
    var status = 0
    var count = 0
    var mappingLength = 0
    var pointer: UnsafeMutablePointer<UInt8>?
    if session == nil {
      channel_stop_when(
        channel,
        { context in
          guard let context else { return 1 }
          let owner = Unmanaged<DropboxHTTP>.fromOpaque(context).takeUnretainedValue()
          return Task.isCancelled || owner.pipe?.active == false ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    defer { withExtendedLifetime((self, transfer)) {} }
    let code = ReadWaiters.run(channel, session: session, control: nil) {
      channel_run(
        channel, "POST", "", -1, range.lowerBound, Int64(range.count), 0, 0, 0, limit,
        &status, &pointer, &count, &mappingLength)
    }
    let data = Remote.takeResponse(pointer, count: count, mappingLength: mappingLength)
    try check()
    if transfer?.rejected == true { throw Self.changed }
    if status == 401 { throw Self.needsLogin }
    if status == 403 { throw Self.denied }
    if status == 429 {
      throw Failure(L("O Dropbox limitou as consultas. Aguarde e tente novamente."), 429)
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
    if let transfer {
      try transfer.verify(data, count: count)
    } else {
      guard channel_no_content_range(channel) != 0, count <= route.limit else { throw Self.invalid }
    }
    return data
  }
}
