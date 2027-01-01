import Foundation

/// WebDAVFS reads aligned blocks alongside a full GET. Its last range
/// can reach the listener just after the full TCP connection closes.
/// Keep at most one single-use continuation for a known sequence.
/// NativeReadDelivery owns the lock. No disk reads run under this lock.
struct NativeReadFlights {
  struct Ticket: Sendable {
    let path: String
    fileprivate let id: UInt64
    // Only a request received during the full response can hold a
    // pending metadata lookup. Tickets themselves never retain a file.
    fileprivate var lookup: UInt64?
  }

  private enum Continuation {
    case awaiting(UInt64)
    case sequential(Int64)
    case seek(Int64)

    func accepts(_ ticket: Ticket, range: Range<Int64>) -> Bool {
      switch self {
      case .awaiting(let id):
        return ticket.lookup == id && !range.isEmpty && range.count <= NativeReadFlights.width
      case .sequential(let end):
        return NativeReadFlights.aligned(range) && range.lowerBound >= end
      case .seek(let start):
        return NativeReadFlights.aligned(range)
          && (range.lowerBound == start || range.lowerBound - start == NativeReadFlights.width)
      }
    }
  }

  private struct Flight {
    let id: UInt64
    var stage: NativeReadStage?
    var lastBlock: Int64?
    var seek: Int64?
    var lookup: UInt64?

    var continuation: Continuation? {
      if let lookup { return .awaiting(lookup) }
      if let lastBlock { return .sequential(lastBlock) }
      if let seek { return .seek(seek) }
      return nil
    }
  }

  private struct Tail {
    let stage: NativeReadStage
    let continuation: Continuation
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

  /// A connection can be accepted during a full send but reach the path
  /// lookup only after it ends. Keep an identifier, never the body. With
  /// two possible owners, wait for the authenticated path instead.
  mutating func arriving() -> Ticket? {
    guard active.count == 1, let (name, sole) = active.first, sole.lookup == nil,
      sole.stage?.versioned == true
    else { return nil }
    return current(name)
  }

  mutating func abandon(_ ticket: Ticket) {
    guard let lookup = ticket.lookup else { return }
    if let current = active[ticket.path], current.id == ticket.id, current.lookup == lookup {
      active[ticket.path]?.lookup = nil
    }
    if let candidate = tail, candidate.id == ticket.id,
      case .awaiting(let waiting) = candidate.continuation, waiting == lookup
    {
      tail = nil
    }
  }

  mutating func current(_ path: String) -> Ticket? {
    if let flight = active[path] {
      var ticket = Ticket(path: path, id: flight.id)
      // Bridge still has to check metadata and HTTP preconditions. Do
      // not drop a verified stage if the 200 finishes during that await.
      // Keep just the most recent waiter, in constant space.
      if let stage = flight.stage, stage.versioned, stage.isFor(path) {
        serial &+= 1
        active[path]?.lookup = serial
        ticket.lookup = serial
      }
      return ticket
    }
    guard let tail, tail.stage.isFor(path) else { return nil }
    if case .awaiting = tail.continuation { return nil }
    return Ticket(path: path, id: tail.id)
  }

  @discardableResult mutating func attach(_ stage: NativeReadStage, to ticket: Ticket) -> Bool {
    guard let flight = active[ticket.path], flight.id == ticket.id, flight.stage == nil,
      stage.isFor(ticket.path)
    else { return false }
    active[ticket.path]?.stage = stage
    return true
  }

  mutating func share(
    _ ticket: Ticket, entry: Entry, range: Range<Int64>, session: UInt64,
    now: ContinuousClock.Instant = .now
  ) -> NativeReadStage? {
    if let current = active[ticket.path], current.id == ticket.id {
      if let lookup = ticket.lookup, lookup == current.lookup {
        active[ticket.path]?.lookup = nil
      }
      guard let stage = current.stage,
        stage.covers(ticket.path, entry: entry, range: range, session: session)
      else { return nil }
      if entry.versioned {
        if Self.aligned(range) {
          active[ticket.path]?.lastBlock = max(current.lastBlock ?? 0, range.upperBound)
        } else if range.count == 32768, range.lowerBound.isMultiple(of: Self.width) {
          // After its 32 KiB probe WebDAVFS can finish the same
          // block or advance directly to the next contiguous one.
          active[ticket.path]?.seek = range.lowerBound
        }
      }
      return stage
    }
    guard let candidate = tail, candidate.id == ticket.id else { return nil }
    // An older metadata completion must not steal the last waiter's slot.
    if case .awaiting(let owner) = candidate.continuation, ticket.lookup != owner { return nil }
    // Even a mismatched range from the owner consumes its opportunity.
    tail = nil
    guard now < candidate.until, entry.versioned,
      candidate.stage.covers(ticket.path, entry: entry, range: range, session: session),
      candidate.continuation.accepts(ticket, range: range)
    else { return nil }
    return candidate.stage
  }

  mutating func finish(
    _ ticket: Ticket, success: Bool, now: ContinuousClock.Instant = .now
  ) -> UInt64? {
    guard active[ticket.path]?.id == ticket.id,
      let current = active.removeValue(forKey: ticket.path), success,
      let continuation = current.continuation, let stage = current.stage, stage.versioned
    else { return nil }
    tail = Tail(stage: stage, continuation: continuation, until: now + Self.lifetime, id: ticket.id)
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
