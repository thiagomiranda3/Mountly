import Foundation
import Network
import Synchronization

/// One transient OAuth return for a desktop client, bound only to IPv4
/// loopback. No callback URL or authorization code reaches application logs.
final class GoogleDriveBrowser: Sendable {
  static let scope = "https://www.googleapis.com/auth/drive.file"
  struct Answer: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let code, redirect, verifier: String
    var description: String { "GoogleDriveBrowser.Answer" }
    var debugDescription: String { description }
  }
  private struct State: Sendable {
    var waiting = true
    var connections: [ObjectIdentifier: NWConnection] = [:]
  }
  private let started = Mutex(false)
  private let state = Mutex(State())
  private let startup = ListenerStartup()
  private let listener: NWListener
  private let stream: AsyncThrowingStream<String, Error>
  private let result: AsyncThrowingStream<String, Error>.Continuation
  private let token: String
  private let verifier: String
  private let id: String
  private let queue = DispatchQueue(label: "Mountly.google.return", qos: .userInitiated)

  private static var unavailable: Failure {
    Failure(L("Não foi possível iniciar o acesso ao Google Drive."))
  }
  private static var failed: Failure {
    Failure(L("Não foi possível confirmar a autorização do Google Drive."))
  }

  init(_ client: GoogleDriveClient) throws {
    id = client.id
    token = try BrowserProof.random()
    verifier = try BrowserProof.random()
    (stream, result) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(1))
    let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    parameters.requiredInterfaceType = .loopback
    guard let listener = try? NWListener(using: parameters) else { throw Self.unavailable }
    self.listener = listener
  }

  deinit { stop() }

  private func stop() {
    let pending = state.withLock { value in
      value.waiting = false
      defer { value.connections.removeAll() }
      return Array(value.connections.values)
    }
    startup.stop()
    listener.cancel()
    for connection in pending { connection.cancel() }
    result.finish(throwing: CancellationError())
  }

  private func port() async throws -> UInt16 {
    try await startup.port(
      start: { signal in
        listener.newConnectionHandler = { [weak self] connection in
          guard let self, let port = self.listener.port?.rawValue else {
            connection.cancel()
            return
          }
          self.accept(connection, port: port)
        }
        listener.stateUpdateHandler = { [weak self] status in
          switch status {
          case .ready:
            signal.yield(self?.listener.port?.rawValue ?? 0)
            signal.finish()
          case .failed:
            signal.finish(throwing: Self.unavailable)
            self?.result.finish(throwing: Self.unavailable)
          case .cancelled:
            signal.finish(throwing: CancellationError())
          default: break
          }
        }
        listener.start(queue: queue)
      }, cancel: { listener.cancel() })
  }

  func authorize(
    timeout: Duration = .seconds(600),
    open: @MainActor @Sendable (URL) -> Bool
  ) async throws -> Answer {
    guard
      started.withLock({ started in
        defer { started = true }
        return !started
      })
    else { throw Self.unavailable }
    defer { stop() }
    return try await withTaskCancellationHandler {
      let port = try await self.port()
      let redirect = "http://127.0.0.1:\(port)/"
      var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
      url.queryItems = [
        URLQueryItem(name: "client_id", value: id),
        URLQueryItem(name: "redirect_uri", value: redirect),
        URLQueryItem(name: "response_type", value: "code"),
        URLQueryItem(name: "scope", value: Self.scope),
        URLQueryItem(name: "prompt", value: "select_account"),
        URLQueryItem(name: "state", value: token),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
        URLQueryItem(name: "code_challenge", value: BrowserProof.challenge(verifier)),
      ]
      try Task.checkCancellation()
      guard let url = url.url, await open(url) else { throw Self.unavailable }
      let deadline = Task { [result] in
        do { try await Task.sleep(for: timeout) } catch { return }
        result.finish(
          throwing: Failure(L("O acesso ao Google Drive expirou. Autorize novamente."), 401))
      }
      defer { deadline.cancel() }
      var iterator = stream.makeAsyncIterator()
      guard let code = try await iterator.next() else { throw CancellationError() }
      try Task.checkCancellation()
      return Answer(code: code, redirect: redirect, verifier: verifier)
    } onCancel: {
      self.stop()
    }
  }

  private func accept(_ connection: NWConnection, port: UInt16) {
    let key = ObjectIdentifier(connection)
    guard
      state.withLock({ value in
        guard value.waiting, value.connections.count < 8 else { return false }
        value.connections[key] = connection
        return true
      })
    else {
      connection.cancel()
      return
    }
    connection.start(queue: queue)
    Task {
      let timeout = Task {
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        connection.cancel()
      }
      defer {
        timeout.cancel()
        state.withLock { $0.connections[key] = nil }
        connection.cancel()
      }
      let io = HTTP(connection)
      let headers = [
        "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store",
        "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
        "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff",
      ]
      guard let request = try? await io.headers(),
        request.method == "GET", request.fields["host"] == "127.0.0.1:\(port)",
        request.fields["transfer-encoding"] == nil, request.fields["content-length"] ?? "0" == "0",
        let response = Self.answer(request.target, state: token),
        state.withLock({ value in
          guard value.waiting else { return false }
          value.waiting = false
          return true
        })
      else {
        try? await io.respond(400, headers)
        return
      }
      let notice = Data(L("Volte ao Mountly para concluir. Você pode fechar esta aba.").utf8)
      try? await io.respond(200, headers, notice)
      switch response {
      case .code(let code):
        result.yield(code)
        result.finish()
      case .denied: result.finish(throwing: CancellationError())
      case .failure: result.finish(throwing: Self.failed)
      }
    }
  }

  enum Reply: Equatable {
    case code(String)
    case denied, failure
  }

  /// Ignore unrelated navigations without consuming the real return.
  static func answer(_ target: String, state: String) -> Reply? {
    guard target.hasPrefix("/?"), target.utf8.count <= 16384,
      !target.contains("#"),
      let parsed = URLComponents(string: target, encodingInvalidCharacters: false),
      parsed.percentEncodedPath == "/", let items = parsed.queryItems, items.count <= 16
    else { return nil }
    var fields: [String: String] = [:]
    let allowed = [
      "state", "code", "scope", "authuser", "hd", "prompt", "iss",
      "error", "error_description", "error_uri",
    ]
    for item in items {
      guard allowed.contains(item.name), fields[item.name] == nil, let value = item.value,
        value.rangeOfCharacter(from: .controlCharacters) == nil
      else { return nil }
      fields[item.name] = value
    }
    guard fields["state"]?.utf8.elementsEqual(state.utf8) == true,
      fields["iss"] == nil || fields["iss"] == "https://accounts.google.com"
    else { return nil }
    if let error = fields["error"] {
      guard fields["code"] == nil else { return nil }
      return error == "access_denied" ? .denied : .failure
    }
    guard let code = fields["code"], (1...8192).contains(code.utf8.count),
      code.utf8.allSatisfy({ 33...126 ~= $0 }),
      fields["error_description"] == nil, fields["error_uri"] == nil
    else { return nil }
    return .code(code)
  }
}
