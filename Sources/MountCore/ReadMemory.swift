import Foundation

/// One hot range per mounted session, with a single process-wide byte limit.
/// The pool never holds a Storage, runs I/O, or waits on a volume queue.
final class ReadMemory: @unchecked Sendable {
  static let shared = ReadMemory(
    bytes: min(32 << 20, max(4 << 20, Int(ProcessInfo.processInfo.physicalMemory / 1024))),
    observePressure: true)
  private struct Block {
    let path: String
    let version: String
    let size: Int64
    let offset: Int64
    let bytes: Data
    let received = ContinuousClock.now
    var access: UInt64
    // Only unfinished speculative windows have priority. No timer is scheduled.
    var pendingUntil: ContinuousClock.Instant?
    func pending(_ now: ContinuousClock.Instant) -> Bool {
      pendingUntil.map { $0 > now } ?? false
    }
  }
  let transfers: ImageTransfers
  private let lock = NSLock()
  private let normal: Int
  private var limit: Int, used = 0, peak = 0
  private var tick: UInt64 = 0
  private var blocks = [UUID: Block]()
  private var reservations = [UUID: Int]()
  private var reserved = 0
  private let source: DispatchSourceMemoryPressure?
  init(bytes: Int, observePressure: Bool = false) {
    transfers = ImageTransfers(bytes: bytes)
    normal = max(0, bytes)
    limit = normal
    source =
      observePressure
      ? DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical]) : nil
    source?.setEventHandler { [weak self] in
      if let self, let event = self.source?.data { self.adjust(event) }
    }
    source?.activate()
  }
  var permitsParallelRead: Bool {
    lock.withLock { limit == normal && normal >= 4 << 20 }
  }
  func adjust(_ event: DispatchSource.MemoryPressureEvent) {
    lock.withLock {
      if event.contains(.critical) {
        limit = 0
      } else if event.contains(.warning) {
        limit = normal / 4
      } else if event.contains(.normal) {
        limit = normal
      }
      trim(to: max(0, limit - reserved))
    }
    transfers.adjust(event)
  }
  private func trim(to target: Int) {
    guard used > target else { return }
    let now = ContinuousClock.now
    while used > target,
      let oldest = blocks.min(by: {
        let a = $0.value.pending(now)
        let b = $1.value.pending(now)
        return a == b ? $0.value.access < $1.value.access : !a
      })
    {
      used -= oldest.value.bytes.count
      blocks[oldest.key] = nil
    }
  }
  private func pendingBytes(except owner: UUID? = nil) -> Int {
    let now = ContinuousClock.now
    var total = 0
    for (id, block) in blocks where id != owner && block.pending(now) {
      total += block.bytes.count
    }
    return total
  }
  var snapshot: (bytes: Int, peak: Int, limit: Int) {
    lock.withLock { (used + reserved, peak, limit) }
  }
  func capacity(_ owner: UUID, budget: Int) -> (bytes: Int, limit: Int, room: Int, pressure: Bool) {
    lock.withLock {
      let lent = reservations[owner] ?? 0
      let current = blocks[owner]?.bytes.count ?? 0
      var room = min(limit - reserved, budget - lent)
      if room > limit - reserved - used + current {
        room = min(room, limit - reserved - pendingBytes(except: owner))
      }
      return (current + lent, min(limit, budget), max(0, room), limit < normal)
    }
  }

  /// Reserve both optional range buffers atomically. No active read is ever
  /// interrupted to satisfy a new pool limit. Release on success or failure.
  func reservePair(_ owner: UUID, budget: Int, unusedOnly: Bool = false) -> Bool {
    lock.withLock {
      let size = 2 * VersionWindow.block
      guard reservations[owner] == nil, normal >= 4 << 20, limit == normal,
        size <= limit - reserved, size <= budget
      else { return false }
      if unusedOnly
        && (used > limit - reserved - size || (blocks[owner]?.bytes.count ?? 0) > budget - size)
      {
        return false
      }
      // A speculative second request must not make Finder reread a
      // previously fetched prefix. Let this download continue serially.
      if used > limit - reserved - size, pendingBytes() > limit - reserved - size {
        return false
      }
      if let existing = blocks[owner], existing.bytes.count > budget - size {
        guard !existing.pending(.now) else { return false }
        used -= blocks.removeValue(forKey: owner)?.bytes.count ?? 0
      }
      trim(to: limit - reserved - size)
      reservations[owner] = size
      reserved += size
      peak = max(peak, used + reserved)
      return true
    }
  }
  func releasePair(_ owner: UUID) {
    lock.withLock { reserved -= reservations.removeValue(forKey: owner) ?? 0 }
  }
  func remove(_ owner: UUID) {
    lock.withLock { used -= blocks.removeValue(forKey: owner)?.bytes.count ?? 0 }
  }
  func put(
    _ owner: UUID, path: String, entry: Entry, at: Int64, bytes: Data, budget: Int = .max,
    requested: Int? = nil
  ) {
    lock.withLock {
      guard !bytes.isEmpty, bytes.count <= limit - reserved,
        bytes.count <= budget - (reservations[owner] ?? 0)
      else { return }
      let room = limit - reserved - bytes.count
      if used - (blocks[owner]?.bytes.count ?? 0) > room, pendingBytes(except: owner) > room {
        return
      }
      used -= blocks.removeValue(forKey: owner)?.bytes.count ?? 0
      trim(to: room)
      tick &+= 1
      blocks[owner] = Block(
        path: path, version: entry.etag, size: entry.size, offset: at, bytes: bytes, access: tick,
        pendingUntil: (requested ?? bytes.count) < bytes.count ? .now + .seconds(2) : nil)
      used += bytes.count
      peak = max(peak, used + reserved)
    }
  }
  /// A consumer can straddle the end of the last prefetch. Return only a
  /// contiguous prefix of the same pinned version. Never join across a gap.
  func get(
    _ owner: UUID, path: String, entry: Entry, at: Int64, count: Int,
    allowPrefix: Bool = false, since: ContinuousClock.Instant? = nil
  ) -> Data? {
    guard count > 0, at >= 0 else { return nil }
    let hit: Block? = lock.withLock {
      guard let block = blocks[owner], block.size == entry.size,
        since.map({ block.received >= $0 }) ?? true,
        block.path.utf8.elementsEqual(path.utf8), block.version.utf8.elementsEqual(entry.etag.utf8),
        block.offset >= 0, at >= block.offset,
        Int(at - block.offset) < block.bytes.count,
        allowPrefix || Int(at - block.offset) <= block.bytes.count - count
      else { return nil }
      tick &+= 1
      blocks[owner]?.access = tick
      if block.pendingUntil != nil {
        let complete = count >= block.bytes.count - Int(at - block.offset)
        blocks[owner]?.pendingUntil = complete ? nil : .now + .seconds(2)
      }
      return block
    }
    guard let hit else { return nil }
    if at == hit.offset && count >= hit.bytes.count { return hit.bytes }
    let start = hit.bytes.startIndex + Int(at - hit.offset)
    let length = min(count, hit.bytes.endIndex - start)
    return hit.bytes.subdata(in: start..<(start + length))
  }
}

#if DEBUG || MOUNTLY_BENCH
  extension Storage {
    /// Test process only. Never ask macOS to change system pressure.
    package static func benchmarkPressure(_ level: String) -> Int {
      switch level {
      case "normal": ReadMemory.shared.adjust(.normal)
      case "warning": ReadMemory.shared.adjust(.warning)
      case "critical": ReadMemory.shared.adjust(.critical)
      default: break
      }
      return ReadMemory.shared.snapshot.limit
    }
  }
#endif
