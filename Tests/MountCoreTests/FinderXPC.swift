import BadgeKit
import Foundation
import Security
import Synchronization
import Testing

private enum Reply: String, Sendable {
  case received, timedOutOpening, timedOutReply, denied, invalidated, activationFailed,
    callbackFailed, replyFailed
  case invalidQuery, invalidView, invalidBadges
}

private final class Exchange: Sendable {
  let start = ContinuousClock.now
  private let marks = Mutex([String]())
  let sink: AsyncStream<Reply>.Continuation
  private let delivered = AsyncStream.makeStream(
    of: ContinuousClock.Instant.self, bufferingPolicy: .bufferingOldest(1))
  private let first = Mutex<ContinuousClock.Instant?>(nil)

  func begin() {
    let now = ContinuousClock.now
    mark("first")
    first.withLock { $0 = now }
    delivered.continuation.yield(now)
    delivered.continuation.finish()
  }

  // On a cold runner the OS can spend seconds before calling the first
  // exported method. Bound startup separately from the actual exchange.
  func watch(open: Duration = .seconds(15), reply: Duration = .seconds(5)) async throws {
    let opening = Task {
      try await Task.sleep(for: open)
      if first.withLock({ $0 == nil }) { finish(.timedOutOpening) }
    }
    defer { opening.cancel() }
    for await started in delivered.stream {
      opening.cancel()
      try await Task.sleep(until: started.advanced(by: reply), clock: .continuous)
      finish(.timedOutReply)
    }
  }

  init(_ sink: AsyncStream<Reply>.Continuation) { self.sink = sink }

  func mark(_ stage: String) {
    let elapsed = start.duration(to: .now).components
    let micros = elapsed.seconds * 1_000_000 + elapsed.attoseconds / 1_000_000_000_000
    marks.withLock { $0.append(stage + "=" + String(micros)) }
  }
  var report: String { marks.withLock { $0.joined(separator: " ") } }
  func finish(_ value: Reply) {
    let started = first.withLock { $0 }
    let result: Reply =
      value == .received && (started.map { $0.duration(to: .now) > .seconds(5) } ?? true)
      ? .timedOutReply : value
    mark(result.rawValue)
    delivered.continuation.finish()
    sink.yield(result)
    sink.finish()
  }
}

/// Preserve the real receiver while measuring the first call delivered by XPC.
private final class TimedReceiver: NSObject, IndicatorView, Sendable {
  private let actual: IndicatorViewReceiver
  private let exchange: Exchange
  init(_ actual: IndicatorViewReceiver, _ exchange: Exchange) {
    self.actual = actual
    self.exchange = exchange
  }
  func activate(_ name: String) {
    if name == "Demo" { exchange.mark("delivered") } else { exchange.begin() }
    actual.activate(name)
  }
  func apply(_ data: Data) {
    exchange.mark("returned")
    actual.apply(data)
  }
}

@MainActor private final class LocalWindow {
  nonisolated static let paths = ["Fotos/001.jpg", "Fotos/002.jpg"]
  private let pending = PendingIndicators()
  private var current: IndicatorWindow?

  init() {
    let key = Data("Demo".utf8)
    pending.enter(key, path: "Fotos")
    for path in Self.paths { pending.request(key, path: path) }
  }

  func activate(_ name: String) -> Data? {
    guard current == nil, var window = pending.take(Data(name.utf8)) else { return nil }
    let query = window.snapshot()
    current = window
    return query.encode()
  }

  func apply(_ bytes: Data) -> Bool {
    guard current?.update(bytes).count == 2 else { return false }
    return current?.mark(Self.paths[0]) == .offline && current?.mark(Self.paths[1]) == .pending
  }
}

/// Exercise both exported protocols on real anonymous XPC connections.
/// This does not register or enable a Finder extension.
private final class LocalFinder: NSObject, NSXPCListenerDelegate, Sendable {
  let window: LocalWindow
  let exchange: Exchange
  let requirement: String
  init(_ exchange: Exchange, window: LocalWindow, requirement: String) {
    self.window = window
    self.exchange = exchange
    self.requirement = requirement
  }

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
    -> Bool
  {
    exchange.mark("accept")
    guard connection.effectiveUserIdentifier == geteuid() else {
      exchange.finish(.denied)
      return false
    }
    IndicatorService.approve(connection, requirement: requirement)
    exchange.mark("approved")
    let receiver = IndicatorViewReceiver(
      activate: { [peer = IndicatorPeer(connection), window, exchange] name in
        Task { @MainActor in
          exchange.mark("activate")
          guard let connection = peer.connection, let bytes = window.activate(name) else {
            exchange.finish(.invalidQuery)
            return
          }
          exchange.mark("query")
          let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
            exchange.finish(.callbackFailed)
          }
          (proxy as? IndicatorHost)?.observe(bytes)
          exchange.mark("queued")
        }
      },
      apply: { [window, exchange] bytes in
        Task { @MainActor in
          exchange.finish(window.apply(bytes) ? .received : .invalidBadges)
        }
      })
    connection.exportedObject = TimedReceiver(receiver, exchange)
    connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
    connection.resume()
    exchange.mark("ready")
    return true
  }
}

@Test func finderXPCDetectsBothMissingDeliveriesAndMissingReplies() async throws {
  for received in [false, true] {
    let (results, sink) = AsyncStream.makeStream(of: Reply.self)
    let exchange = Exchange(sink)
    if received { exchange.begin() }
    let watch = Task { try await exchange.watch(open: .milliseconds(25), reply: .milliseconds(25)) }
    defer { watch.cancel() }
    var result = results.makeAsyncIterator()
    let outcome = await result.next()
    #expect(outcome == (received ? .timedOutReply : .timedOutOpening))
  }
}

@Test func finderRoundTripsThroughAnonymousXPC() async throws {
  let repeats = ProcessInfo.processInfo.environment["MOUNTLY_XPC_ROUNDS"].flatMap(Int.init) ?? 1
  let delay = ProcessInfo.processInfo.environment["MOUNTLY_XPC_DELAY_MS"].flatMap(Int.init) ?? 0
  try #require((1...128).contains(repeats) && (0...10_000).contains(delay))
  for i in 0..<repeats { try await roundTrip(delay: i == 0 ? delay : 0) }
}

private func roundTrip(delay: Int) async throws {
  let (stream, sink) = AsyncStream.makeStream(of: Reply.self, bufferingPolicy: .bufferingOldest(1))
  let exchange = Exchange(sink)
  var code: SecCode?
  try #require(SecCodeCopySelf([], &code) == errSecSuccess)
  let own = try #require(code)
  var object: SecStaticCode?
  try #require(SecCodeCopyStaticCode(own, [], &object) == errSecSuccess)
  let executable = try #require(object)
  var raw: CFDictionary?
  try #require(
    SecCodeCopySigningInformation(
      executable, SecCSFlags(rawValue: kSecCSSigningInformation),
      &raw) == errSecSuccess)
  let info = try #require(raw as? [String: Any])
  let identifier = try #require(info[kSecCodeInfoIdentifier as String] as? String)
  let hash = try #require(info[kSecCodeInfoUnique as String] as? Data)
  let hex = hash.map { String(format: "%02x", $0) }.joined()
  let rule = "identifier \"\(identifier)\" and cdhash H\"\(hex)\""
  exchange.mark("identity")
  let provider = LocalFinder(exchange, window: await LocalWindow(), requirement: rule)
  let listener = NSXPCListener.anonymous()
  listener.delegate = provider
  listener.resume()
  let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
  IndicatorService.configure(connection, requirement: rule)
  connection.exportedObject = IndicatorHostReceiver {
    [peer = IndicatorPeer(connection)] view in
    exchange.mark("observe")
    guard let connection = peer.connection, view.paths == LocalWindow.paths,
      let result = view.response([.offline, .pending])
    else {
      exchange.finish(.invalidView)
      return
    }
    let proxy = connection.remoteObjectProxyWithErrorHandler { _ in exchange.finish(.replyFailed) }
    (proxy as? IndicatorView)?.apply(result)
    exchange.mark("replied")
  }
  connection.invalidationHandler = { exchange.finish(.invalidated) }
  connection.resume()
  let timeout = Task { try await exchange.watch() }
  defer {
    timeout.cancel()
    sink.finish()
    connection.invalidate()
    listener.invalidate()
    withExtendedLifetime(provider) {}
  }
  let proxy = connection.remoteObjectProxyWithErrorHandler { _ in exchange.finish(.activationFailed)
  }
  let view = try #require(proxy as? IndicatorView)
  if delay > 0 {
    exchange.mark("delay")
    try await Task.sleep(for: .milliseconds(delay))
  }
  exchange.mark("send")
  view.activate("../outside")
  view.activate("Demo")
  var result = stream.makeAsyncIterator()
  let outcome = await result.next()
  exchange.mark("resumed")
  let details = exchange.report
  print("FINDER_XPC us", details)
  #expect(outcome == .received, "Exchange timing \(details)")
}
