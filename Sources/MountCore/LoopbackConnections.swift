import Foundation
import Network

/// HTTP/1.1 connections from DiskImages or the WebDAV client on this Mac.
/// One shared idle timer per volume for headers and closing failed uploads.
/// There is no timer during a normal transfer or once all clients leave.
final class LoopbackConnections: @unchecked Sendable {
  struct Counts: Sendable {
    var accepted = 0
    var requests = 0
    var eligible = 0
    var live = 0
    var peak = 0
    var failed = 0
    var lastStatus: Int?
  }

  private struct Client {
    let connection: NWConnection
    var deadline: DispatchTime?
  }

  // Large directories can cause thousands of 4 KiB reads in a fraction
  // of a second. Avoid forced reconnects in the middle of a typical scan.
  static let limit = 4096
  static let idleSeconds = 5
  private let lock = NSLock()
  private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
  private var armed = false
  private var stopped = false
  private var counts = Counts()
  private var clients = [ObjectIdentifier: Client]()

  init() {
    timer.setEventHandler { [weak self] in self?.expire() }
    timer.activate()
  }
  deinit { stop() }

  var statistics: Counts { lock.withLock { counts } }
  #if DEBUG
    var timerArmed: Bool { lock.withLock { armed } }

    /// Observe only the single fixture socket. No test clock in production.
    var inputDeadline: DispatchTime? {
      lock.withLock { clients.count == 1 ? clients.values.first?.deadline : nil }
    }
  #endif

  /// Account for incomplete headers too. A cancelled client can hold at most
  /// one slot until the header timeout. Response bodies have no idle timer.
  func accept(_ connection: NWConnection) -> Bool {
    lock.withLock {
      guard !stopped, clients.count < 128 else { return false }
      clients[ObjectIdentifier(connection)] = Client(connection: connection)
      counts.accepted += 1
      counts.live = clients.count
      counts.peak = max(counts.peak, clients.count)
      armDeadline(connection)
      return true
    }
  }

  private func armDeadline(_ connection: NWConnection) {
    // A late completion for an already retired client must not arm a
    // stray wake-up on a mounted but otherwise idle volume.
    guard let index = clients.index(forKey: ObjectIdentifier(connection)) else { return }
    let deadline = DispatchTime.now() + .seconds(Self.idleSeconds)
    clients.values[index].deadline = deadline
    if !armed {
      timer.schedule(deadline: deadline, leeway: .milliseconds(100))
      armed = true
    }
  }

  @discardableResult func watchInput(_ connection: NWConnection) -> Bool {
    lock.withLock {
      guard !stopped, clients[ObjectIdentifier(connection)] != nil else { return false }
      armDeadline(connection)
      return true
    }
  }

  func received(_ connection: NWConnection, reusable: Bool) -> Bool {
    lock.withLock {
      let id = ObjectIdentifier(connection)
      guard !stopped, clients[id] != nil else { return false }
      clients[id]?.deadline = nil
      counts.requests += 1
      if reusable { counts.eligible += 1 }
      return true
    }
  }

  func failed(_ error: Error) {
    lock.withLock {
      counts.failed += 1
      counts.lastStatus = (error as? Failure)?.status ?? (error as NSError).code
    }
  }

  func remove(_ connection: NWConnection) {
    lock.withLock {
      clients[ObjectIdentifier(connection)] = nil
      counts.live = clients.count
      if clients.isEmpty, armed {
        timer.schedule(deadline: .distantFuture)
        armed = false
      }
    }
  }

  func expire(at now: DispatchTime = .now()) {
    let expired: [NWConnection] = lock.withLock {
      guard !stopped else { return [] }
      armed = false
      var next: DispatchTime?
      var expired = [NWConnection]()
      for (key, client) in clients {
        guard let deadline = client.deadline else { continue }
        if deadline <= now {
          expired.append(client.connection)
          clients[key] = nil
        } else {
          next = min(next ?? deadline, deadline)
        }
      }
      counts.live = clients.count
      if let next {
        timer.schedule(deadline: next, leeway: .milliseconds(100))
        armed = true
      }
      return expired
    }
    for connection in expired { connection.cancel() }
  }

  /// A WebDAV request may already be receiving or sealing the user's
  /// document. Retire its socket after this one response, even if it
  /// had been eligible for another read before ejection.
  func stop(finishingActive: Bool = false) {
    let active: [NWConnection] = lock.withLock {
      guard !stopped else { return [] }
      stopped = true
      armed = false
      timer.cancel()
      let active = clients.values.compactMap { client in
        finishingActive && client.deadline == nil ? nil : client.connection
      }
      clients.removeAll()
      counts.live = 0
      return active
    }
    for connection in active { connection.cancel() }
  }
}
