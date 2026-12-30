import CryptoKit
import Foundation

/// macOS can request a tail range again after the entire GET. Keep
/// both proofs. Each extra range must also match the source before MOVE.
package struct FinderDelivery: Sendable {
  let digest: Data
  var ranges: [DigestTransfer.RangeProof] = []
}

/// Content already sent by a protected WebDAV bridge. A server can reuse
/// an ETag for different bytes. A fresh PROPFIND must never replace the
/// evidence collected by GET. This is not a receipt from the destination.
///
/// FinderVersions owns the lock. Only the request-local Reader performs
/// hashing, outside that lock. No file data, paths or timers are stored.
struct FinderReadProofs {
  typealias Key = SHA256.Digest

  struct Reader {
    fileprivate let replay: Range<Int64>?
    fileprivate let key: Key
    fileprivate let id: UInt64
    fileprivate let end: Int64
    fileprivate var next: Int64
    fileprivate var hash: SHA256

    mutating func received(_ bytes: Data) {
      guard next >= 0, Int64(bytes.count) <= end - next else {
        next = -1
        return
      }
      hash.update(data: bytes)
      next += Int64(bytes.count)
    }
  }

  private enum State {
    case pending(UInt64, coversFile: Bool)
    case prefix(Int64, SHA256)
    case complete
    case incomplete
    case conflict

    var collecting: Bool {
      if case .pending = self { return true }
      return false
    }

    var acceptsReplay: Bool {
      switch self {
      case .pending(_, true), .complete: return true
      default: return false
      }
    }
  }

  private struct Read {
    let session: UInt64
    let version: Key
    let size: Int64
    var touched: ContinuousClock.Instant
    var state: State
    var digest: Data?
    var checking = Set<UInt64>()
    var ranges = [DigestTransfer.RangeProof]()

    mutating func record(_ range: Range<Int64>, digest: Data) {
      if let same = ranges.first(where: { $0.range == range }) {
        if same.digest != digest { state = .conflict }
        return
      }
      // Bound both storage and extra hashing during the later check.
      // Forgetting a range could hide an inconsistent cached read.
      guard ranges.count < FinderReadProofs.maxReplays,
        ranges.reduce(size, { $0 - Int64($1.range.count) }) >= Int64(range.count)
      else {
        state = .conflict
        return
      }
      ranges.append(.init(range: range, digest: digest))
    }
  }

  private var reads = [Key: Read]()
  private var serial: UInt64 = 0
  private var overflow = false
  static let capacity = 512
  static let maxReplays = 8

  mutating func begin(
    _ key: Key, entry: Entry, range: Range<Int64>, session: UInt64,
    at now: ContinuousClock.Instant
  ) -> Reader? {
    if reads.count >= Self.capacity, reads[key] == nil {
      // Losing the oldest proof must not permit a metadata-only delete.
      // Start a new bounded set. Only fresh complete reads can qualify.
      reads.removeAll(keepingCapacity: true)
      overflow = true
    }
    let version = SHA256.hash(data: Data(entry.etag.utf8))
    var read = Read(
      session: session, version: version, size: entry.size, touched: now, state: .incomplete)
    defer { reads[key] = read }
    guard entry.versioned, !entry.directory, range.lowerBound >= 0, range.upperBound <= entry.size
    else { return nil }
    var hash = SHA256()
    var start: Int64 = 0
    if let prior = reads[key], prior.session == session,
      prior.state.collecting || !prior.checking.isEmpty
        || prior.touched.duration(to: now) < .seconds(120)
    {
      guard prior.version == version, prior.size == entry.size else {
        read.state = .conflict
        return nil
      }
      read = prior
      read.touched = now
      // A native read can race the same full download. Neither the
      // first nor the last completion decides which bytes to trust.
      if read.state.acceptsReplay, range != 0..<entry.size, !range.isEmpty {
        guard read.checking.count < Self.maxReplays else {
          read.state = .conflict
          return nil
        }
        serial &+= 1
        read.checking.insert(serial)
        return Reader(
          replay: range, key: key, id: serial, end: range.upperBound, next: range.lowerBound,
          hash: hash)
      }
      switch prior.state {
      case .pending, .conflict:
        read.state = .conflict
        return nil
      case .prefix(let position, let partial) where range.lowerBound == position:
        hash = partial
        start = position
      case .prefix(let position, let partial) where range.lowerBound == 0:
        read.record(0..<position, digest: Data(partial.finalize()))
        if case .conflict = read.state { return nil }
      default: break
      }
    }
    guard start == range.lowerBound else {
      read.state = .incomplete
      return nil
    }
    serial &+= 1
    read.state = .pending(serial, coversFile: range.upperBound == entry.size)
    return Reader(replay: nil, key: key, id: serial, end: range.upperBound, next: start, hash: hash)
  }

  mutating func end(_ reader: Reader, success: Bool, at now: ContinuousClock.Instant) {
    guard var read = reads[reader.key] else { return }
    defer { reads[reader.key] = read }
    if let range = reader.replay {
      guard read.checking.remove(reader.id) != nil else { return }
      read.touched = now
      guard read.state.acceptsReplay, success, reader.next == reader.end else {
        read.state = .conflict
        return
      }
      read.record(range, digest: Data(reader.hash.finalize()))
      return
    }
    guard case .pending(let id, _) = read.state, id == reader.id else { return }
    read.touched = now
    guard success, reader.next == reader.end else {
      read.state = .incomplete
      return
    }
    if reader.next < read.size {
      read.state = .prefix(reader.next, reader.hash)
    } else {
      let digest = Data(reader.hash.finalize())
      if let previous = read.digest, previous != digest {
        read.state = .conflict
        return
      }
      read.digest = digest
      read.state = .complete
    }
  }

  func expected(_ key: Key, tag: String, session: UInt64, at now: ContinuousClock.Instant) throws
    -> FinderDelivery?
  {
    guard let read = reads[key] else {
      if overflow { throw FinderVersions.missing }
      return nil
    }
    guard read.session == session, read.touched.duration(to: now) < .seconds(120),
      read.version == SHA256.hash(data: Data(tag.utf8)), case .complete = read.state,
      read.checking.isEmpty, let digest = read.digest
    else { throw FinderVersions.missing }
    return FinderDelivery(digest: digest, ranges: read.ranges)
  }
}
