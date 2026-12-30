import Foundation

/// WebDAVFS reads aligned blocks alongside a full GET. Its last range
/// can reach the listener just after the full TCP connection closes.
/// Keep at most one single-use continuation for a known sequence.
/// NativeReadDelivery owns the lock. No disk reads run under this lock.
struct NativeReadFlights {
  struct Ticket: Sendable {
    let path: String
    fileprivate let id: UInt64
  }
  private struct Flight {
    let id: UInt64
    var stage: NativeReadStage?
    var lastBlock: Int64?
  }
  private struct Tail {
    let stage: NativeReadStage
    let previous: Int64
    let until: ContinuousClock.Instant
    let id: UInt64
  }
  private var active = [String: Flight]()
  private var tail: Tail?
  private var serial: UInt64 = 0
  static let lifetime = Duration.milliseconds(8)
  static let width: Int64 = 1 << 20
  static func aligned(_ range: Range<Int64>) -> Bool {
    range.count == width && range.lowerBound.isMultiple(of: width)
  }

  // A change affects at most one named flight and the single tail.
  // Global invalidation drops the dictionary all at once, without
  // copying it. The caller releases these references after unlocking.
  enum Retained: Sendable {
    case named(NativeReadStage?, NativeReadStage?)
    case all(NativeReadFlights)
  }
  func retaining(_ path: String?) -> Retained {
    guard let path else { return .all(self) }
    return .named(active[path]?.stage, tail?.stage)
  }

  // Reserve before looking up metadata. A slow preparation cannot
  // reintroduce an older body after a new open or a local mutation.
  mutating func begin(_ path: String) -> Ticket {
    invalidate(path)
    serial &+= 1
    active[path] = Flight(id: serial)
    return Ticket(path: path, id: serial)
  }

  func current(_ path: String) -> Ticket? {
    if let current = active[path] { return Ticket(path: path, id: current.id) }
    guard let tail, tail.stage.isFor(path) else { return nil }
    return Ticket(path: path, id: tail.id)
  }

  mutating func attach(_ stage: NativeReadStage, to ticket: Ticket) {
    guard let flight = active[ticket.path], flight.id == ticket.id, flight.stage == nil,
      stage.isFor(ticket.path)
    else { return }
    active[ticket.path]?.stage = stage
  }

  mutating func share(
    _ ticket: Ticket, entry: Entry, range: Range<Int64>, session: UInt64,
    now: ContinuousClock.Instant = .now
  ) -> NativeReadStage? {
    let block = Self.aligned(range)
    if let current = active[ticket.path], current.id == ticket.id,
      let stage = current.stage,
      stage.covers(ticket.path, entry: entry, range: range, session: session)
    {
      if block && entry.versioned {
        active[ticket.path]?.lastBlock = max(current.lastBlock ?? 0, range.upperBound)
      }
      return stage
    }
    // Even a mismatched range consumes its opportunity. Neither another
    // request nor a delayed release of a previous body extends the window.
    guard let candidate = tail, candidate.id == ticket.id else { return nil }
    tail = nil
    guard block, now < candidate.until, range.lowerBound >= candidate.previous,
      candidate.stage.covers(ticket.path, entry: entry, range: range, session: session)
    else { return nil }
    return candidate.stage
  }

  mutating func finish(
    _ ticket: Ticket, success: Bool, now: ContinuousClock.Instant = .now
  ) -> UInt64? {
    guard active[ticket.path]?.id == ticket.id,
      let current = active.removeValue(forKey: ticket.path), success,
      let previous = current.lastBlock, let stage = current.stage
    else { return nil }
    tail = Tail(stage: stage, previous: previous, until: now + Self.lifetime, id: ticket.id)
    return ticket.id
  }

  @discardableResult mutating func expire(_ id: UInt64) -> NativeReadStage? {
    guard tail?.id == id else { return nil }
    defer { tail = nil }
    return tail?.stage
  }

  mutating func invalidate(_ path: String? = nil) {
    if let path {
      if tail?.stage.isFor(path) == true { tail = nil }
      active.removeValue(forKey: path)
    } else {
      tail = nil
      active.removeAll()
    }
  }
}
