import BadgeKit
import Foundation
import Security
import Testing

/// Exercise both exported protocols on real anonymous XPC connections.
/// This does not register or enable a Finder extension.
private final class LocalFinder: NSObject, NSXPCListenerDelegate, Sendable {
  let query = VisibleItems(["Fotos/001.jpg", "Fotos/002.jpg"])
  let sink: AsyncStream<Bool>.Continuation
  let requirement: String
  init(_ sink: AsyncStream<Bool>.Continuation, requirement: String) {
    self.sink = sink
    self.requirement = requirement
  }

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
    -> Bool
  {
    guard connection.effectiveUserIdentifier == geteuid() else { return false }
    IndicatorService.approve(connection, requirement: requirement)
    connection.exportedObject = IndicatorViewReceiver(
      activate: { [peer = IndicatorPeer(connection), query, sink] name in
        guard let connection = peer.connection, name == "Demo", let bytes = query.encode() else {
          sink.yield(false)
          return
        }
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in sink.yield(false) }
        (proxy as? IndicatorHost)?.observe(bytes)
      },
      apply: { [query, sink] bytes in
        sink.yield(query.read(bytes) == [.offline, .pending])
      })
    connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
    connection.resume()
    return true
  }
}

@Test func finderRoundTripsThroughAnonymousXPC() async throws {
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
  let (stream, sink) = AsyncStream.makeStream(of: Bool.self)
  let provider = LocalFinder(sink, requirement: rule)
  let listener = NSXPCListener.anonymous()
  listener.delegate = provider
  listener.resume()
  let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
  IndicatorService.configure(connection, requirement: rule)
  connection.exportedObject = IndicatorHostReceiver {
    [peer = IndicatorPeer(connection), query = provider.query] view in
    guard let connection = peer.connection, view.id == query.id, view.paths == query.paths,
      let result = view.response([.offline, .pending])
    else {
      sink.yield(false)
      return
    }
    let proxy = connection.remoteObjectProxyWithErrorHandler { _ in sink.yield(false) }
    (proxy as? IndicatorView)?.apply(result)
  }
  connection.invalidationHandler = { sink.finish() }
  connection.resume()
  let timeout = Task {
    try await Task.sleep(for: .seconds(5))
    sink.finish()
  }
  defer {
    timeout.cancel()
    sink.finish()
    connection.invalidate()
    listener.invalidate()
    withExtendedLifetime(provider) {}
  }
  let proxy = connection.remoteObjectProxyWithErrorHandler { _ in sink.yield(false) }
  let view = try #require(proxy as? IndicatorView)
  view.activate("../outside")
  view.activate("Demo")
  var result = stream.makeAsyncIterator()
  #expect(await result.next() == true)
}
