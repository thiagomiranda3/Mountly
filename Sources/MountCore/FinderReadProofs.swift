import CryptoKit
import Foundation

/// macOS can request a tail range again after the entire GET. Keep
/// both proofs. Each extra range must also match the source before MOVE.
package struct FinderDelivery: Sendable {
  let digest: Data
  var ranges: [DigestTransfer.RangeProof] = []
}

/// Content already sent by a writable Finder volume. A server can reuse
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
    fileprivate var resuming = false
    fileprivate var staged: Data?

    /// A full, immutable native response, or the entire file independently
    /// checked while preparing a dated resume. Never the hash of a suffix.
    mutating func verifiedNativeBody(_ digest: Data) {
      guard next == 0 || resuming, digest.count == SHA256.Digest.byteCount else { return }
      staged = digest
    }

    mutating func received(_ bytes: Data) {
      guard next >= 0, Int64(bytes.count) <= end - next else {
        next = -1
        return
      }
      hash.update(data: bytes)
      next += Int64(bytes.count)
    }
  }

  /// A protected S3 move may retain the version after WebDAVFS reopens
  /// an interrupted download. Keep evidence of what was actually sent as
  /// well as the identity of the complete staged file. This can never
  /// become an editor receipt or authorize an unprotected DELETE.
  private struct ResumedRead {
    let staged: Data
    let expires: ContinuousClock.Instant
    var ranges: [DigestTransfer.RangeProof]

    mutating func complete(_ reader: Reader, range: Range<Int64>) -> Bool {
      guard reader.next == reader.end, reader.staged == staged else { return false }
      let hash = Data(reader.hash.finalize())
      if let prior = ranges.first(where: { $0.range == range }) {
        return prior.digest == hash
      }
      // Reject excess replays. Never discard an earlier comparison.
      guard ranges.count < FinderReadProofs.maxReplays else { return false }
      ranges.append(.init(range: range, digest: hash))
      return true
    }
  }

  private enum State {
    case pending(UInt64, coversFile: Bool, fromStart: Bool)
    case prefix(Int64, SHA256)
    case complete
    case incomplete
    case interrupted(sentThrough: Int64, archive: ResumedRead?)
    case conflict

    var collecting: Bool {
      if case .pending = self { return true }
      return false
    }

    var acceptsReplay: Bool {
      switch self {
      case .pending(_, true, _), .complete: return true
      default: return false
      }
    }
  }

  struct Identity: Equatable, Sendable {
    let size: Int64
    let name: Key
    let modified: Date

    init(_ entry: Entry) {
      size = entry.size
      name = SHA256.hash(data: Data(entry.name.utf8))
      modified = entry.modified
    }
  }

  func identity(_ key: Key) -> Identity? { reads[key]?.identity }

  private struct Read {
    let session: UInt64
    let version: Key
    let identity: Identity
    var size: Int64 { identity.size }
    var touched: ContinuousClock.Instant
    var state: State
    var digest: Data?
    var checking = Set<UInt64>()
    var ranges = [DigestTransfer.RangeProof]()
    var blocks = [Int64: Data]()
    var replayBytes: Int64 = 0

    mutating func record(_ range: Range<Int64>, digest: Data, budget: Int) {
      let aligned = NativeReadFlights.aligned(range)
      let known = aligned ? blocks[range.lowerBound] : ranges.first { $0.range == range }?.digest
      if let known {
        if known != digest { state = .conflict }
        return
      }
      // WebDAVFS asks for many nonoverlapping 1 MiB blocks during a
      // large GET. Preserve every distinct hash. Never turn a saturated
      // or inconsistent proof into permission to retire a source.
      guard Int64(range.count) <= size - replayBytes,
        aligned ? blocks.count < budget : ranges.count < FinderReadProofs.maxReplays
      else {
        state = .conflict
        return
      }
      replayBytes += Int64(range.count)
      if aligned {
        blocks[range.lowerBound] = digest
      } else {
        ranges.append(.init(range: range, digest: digest))
      }
    }
  }

  private var reads = [Key: Read]()
  private var serial: UInt64 = 0
  private var history = FinderPathHistory()
  private var order = [Key]()
  private var nextSlot = 0
  static let capacity = 512
  static let maxReplays = 8
  private let blockBudget: Int
  private var blocksInUse = 0

  init(blockBudget: Int = 8192) { self.blockBudget = blockBudget }

  // Remove the value before updating it so large dictionaries are not
  // copied at each replay. The budget is shared across the entire bridge.
  private mutating func take(_ key: Key) -> Read? {
    guard let read = reads.removeValue(forKey: key) else { return nil }
    blocksInUse -= read.blocks.count
    return read
  }

  private mutating func put(_ key: Key, _ read: Read) {
    var kept = read
    if case .conflict = kept.state {
      kept.blocks.removeAll()
      kept.ranges.removeAll()
    }
    blocksInUse += kept.blocks.count
    reads[key] = kept
  }

  private mutating func available(for read: Read, at now: ContinuousClock.Instant) -> Int {
    if blocksInUse + read.blocks.count >= blockBudget {
      // No periodic cleanup. Expired evidence still blocks a delete, but
      // can relinquish its block hashes when another large read needs them.
      let expired = reads.compactMap { key, item in
        !item.blocks.isEmpty && !item.state.collecting && item.checking.isEmpty
          && item.touched.duration(to: now) >= .seconds(120) ? key : nil
      }
      for key in expired {
        guard var item = take(key) else { continue }
        item.state = .conflict
        put(key, item)
      }
    }
    return blockBudget - blocksInUse
  }

  /// Replace one finished receipt at a time. Preserve in-flight native
  /// transfers and overlapping range checks even while copying a large
  /// tree. A skipped key must also require a fresh read before mutation.
  private mutating func admit(_ key: Key) -> Bool {
    if order.count < Self.capacity {
      order.append(key)
      return true
    }
    for _ in order.indices {
      let index = nextSlot
      nextSlot = (index + 1) % Self.capacity
      let candidate = order[index]
      guard let old = reads[candidate], !old.state.collecting, old.checking.isEmpty
      else { continue }
      history.add(candidate)
      _ = take(candidate)
      order[index] = key
      return true
    }
    history.add(key)
    return false
  }

  mutating func begin(
    _ key: Key, entry: Entry, range: Range<Int64>, session: UInt64,
    at now: ContinuousClock.Instant, webDAV: Bool = false, editing: Bool = false
  ) -> Reader? {
    if reads[key] == nil, !admit(key) { return nil }
    let version = SHA256.hash(data: Data(entry.etag.utf8))
    var read = Read(
      session: session, version: version, identity: Identity(entry),
      touched: now, state: .incomplete)
    let prior = take(key)
    defer { put(key, read) }
    // Keep the exact raw listing token in the receipt even for a DAV
    // candidate. The subsequent conditional GET must prove it separately.
    guard editing || entry.versioned || (webDAV && entry.canCheckDAVRetention),
      !entry.directory, range.lowerBound >= 0, range.upperBound <= entry.size
    else { return nil }
    var hash = SHA256()
    var start: Int64 = 0
    if let prior, prior.session == session,
      editing || prior.state.collecting || !prior.checking.isEmpty
        || prior.touched.duration(to: now) < .seconds(120)
    {
      guard prior.version == version, prior.identity == read.identity else {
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
      case .interrupted(let end, let archive)
      where editing && range.lowerBound > 0 && range.lowerBound <= end
        && !range.isEmpty && range.upperBound == entry.size && read.checking.isEmpty:
        // Ordinary reopens (including ditto's chmod) retain only the
        // interruption. A protected staged read can also collect a suffix
        // for an independent comparison before moving to S3 trash.
        guard let archive, now < archive.expires else { return nil }
        serial &+= 1
        read.checking.insert(serial)
        return Reader(
          replay: range, key: key, id: serial, end: range.upperBound, next: range.lowerBound,
          hash: hash, resuming: true)
      case .pending, .conflict:
        read.state = .conflict
        return nil
      case .prefix(let position, let partial) where range.lowerBound == position:
        hash = partial
        start = position
      case .prefix(let position, let partial) where range.lowerBound == 0:
        let budget = available(for: read, at: now)
        read.record(0..<position, digest: Data(partial.finalize()), budget: budget)
        if case .conflict = read.state { return nil }
      default: break
      }
    }
    guard start == range.lowerBound else {
      read.state = .incomplete
      return nil
    }
    serial &+= 1
    read.state = .pending(
      serial, coversFile: range.upperBound == entry.size, fromStart: range.lowerBound == 0)
    return Reader(replay: nil, key: key, id: serial, end: range.upperBound, next: start, hash: hash)
  }

  mutating func end(_ reader: Reader, success: Bool, at now: ContinuousClock.Instant) {
    guard var read = take(reader.key) else { return }
    defer { put(reader.key, read) }
    if let range = reader.replay {
      guard read.checking.remove(reader.id) != nil else { return }
      read.touched = now
      if reader.resuming {
        guard case .interrupted(let end, var archive?) = read.state else {
          read.state = .conflict
          return
        }
        let accepted = success && now < archive.expires && archive.complete(reader, range: range)
        read.state = .interrupted(sentThrough: end, archive: accepted ? archive : nil)
        return
      }
      guard read.state.acceptsReplay, success, reader.next == reader.end else {
        read.state = .conflict
        return
      }
      let budget = available(for: read, at: now)
      read.record(range, digest: Data(reader.hash.finalize()), budget: budget)
      return
    }
    guard case .pending(let id, _, _) = read.state, id == reader.id else { return }
    read.touched = now
    guard success, reader.next == reader.end else {
      guard !success, reader.end == read.size, reader.next >= 0 else {
        read.state = .incomplete
        return
      }
      var archive: ResumedRead?
      if let staged = reader.staged, reader.next > 0, reader.next < read.size,
        read.checking.isEmpty, read.blocks.isEmpty, read.ranges.isEmpty
      {
        guard read.digest == nil || read.digest == staged else {
          read.state = .conflict
          return
        }
        let prefix = DigestTransfer.RangeProof(
          range: 0..<reader.next, digest: Data(reader.hash.finalize()))
        archive = ResumedRead(staged: staged, expires: now + .seconds(120), ranges: [prefix])
      }
      read.state = .interrupted(sentThrough: reader.next, archive: archive)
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

  func expected(
    _ key: Key, tag: String, session: UInt64, at now: ContinuousClock.Instant,
    protectedS3: Bool = false
  ) throws -> FinderDelivery? {
    guard let read = reads[key] else {
      if history.contains(key) { throw FinderVersions.missing }
      return nil
    }
    guard read.session == session, read.touched.duration(to: now) < .seconds(120),
      read.version == SHA256.hash(data: Data(tag.utf8)), read.checking.isEmpty
    else { throw FinderVersions.missing }
    if protectedS3, case .interrupted(_, let archive?) = read.state,
      now < archive.expires, archive.ranges.count > 1
    {
      return FinderDelivery(digest: archive.staged, ranges: archive.ranges)
    }
    guard case .complete = read.state, let digest = read.digest else {
      throw FinderVersions.missing
    }
    return delivery(of: read, digest: digest)
  }

  enum ArchiveRead { case receiving, interrupted }

  /// ditto can reopen a freshly extracted file for chmod while WebDAVFS
  /// is still discarding the full response on another connection. This
  /// signal is only for restricting a lock. It cannot approve a mutation
  /// and does not finish, remove or replace the outstanding reader.
  func archiveRead(_ key: Key, entry: Entry, session: UInt64) -> ArchiveRead? {
    guard let read = reads[key], read.session == session, read.checking.isEmpty,
      !entry.directory, entry.size > 0, read.identity == Identity(entry),
      read.version == SHA256.hash(data: Data(entry.etag.utf8))
    else { return nil }
    switch read.state {
    case .interrupted: return .interrupted
    case .pending(_, true, true)
    where read.digest == nil && read.ranges.isEmpty && read.blocks.isEmpty:
      return .receiving
    default: return nil
    }
  }

  /// Only bytes delivered to this Mac can authorize replacing a document.
  /// Directory refreshes and HEAD responses never enter this table. Edits
  /// can take longer than a trash review, so keep the last proof until the
  /// session changes or the bounded table evicts it.
  func forSave(_ key: Key, entry: Entry?, session: UInt64) throws -> FinderDelivery? {
    guard let read = reads[key] else {
      if history.contains(key) { throw FinderVersions.documentChanged }
      return nil
    }
    guard let entry, !entry.directory, read.session == session, read.identity == Identity(entry),
      read.version == SHA256.hash(data: Data(entry.etag.utf8))
    else { throw FinderVersions.documentChanged }
    switch read.state {
    case .complete where read.checking.isEmpty:
      guard let digest = read.digest else { throw FinderVersions.documentChanged }
      return delivery(of: read, digest: digest)
    case .conflict:
      throw FinderVersions.documentChanged
    case .pending, .interrupted, .prefix, .incomplete, .complete:
      // Opening a Quick Look preview can take a write lock after
      // abandoning a GET. This remains a failed precondition, even if
      // the remote identity has not changed. Only LOCK uses the hint.
      throw Failure(incompleteFinderRead: FinderVersions.documentChanged.message)
    }
  }

  /// Never let a later save adopt a peer's intervening bytes. A confirmed
  /// local write advances an existing proof without filling this table for
  /// every newly created item in a folder copy.
  mutating func advanced(
    _ key: Key, entry: Entry, digest: Data, session: UInt64, at now: ContinuousClock.Instant
  ) {
    guard var old = take(key) else { return }
    guard old.session == session, !old.state.collecting, old.checking.isEmpty,
      !entry.directory, digest.count == SHA256.Digest.byteCount
    else {
      old.state = .conflict
      put(key, old)
      return
    }
    let saved = Read(
      session: session, version: SHA256.hash(data: Data(entry.etag.utf8)),
      identity: Identity(entry),
      touched: now, state: .complete, digest: digest)
    put(key, saved)
  }

  private func delivery(of read: Read, digest: Data) -> FinderDelivery {
    var ranges = read.ranges
    ranges.reserveCapacity(ranges.count + read.blocks.count)
    for (start, hash) in read.blocks {
      ranges.append(.init(range: start..<(start + NativeReadFlights.width), digest: hash))
    }
    return FinderDelivery(digest: digest, ranges: ranges)
  }
}
