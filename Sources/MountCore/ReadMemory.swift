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
    var access: UInt64
  }
  private let lock = NSLock()
  private let normal: Int
  private var limit: Int, used = 0, peak = 0
  private var tick: UInt64 = 0
  private var blocks = [UUID: Block]()
  private var reservations = [UUID: Int]()
  private var reserved = 0
  private let source: DispatchSourceMemoryPressure?
  init(bytes: Int, observePressure: Bool = false) {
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
  }
  private func trim(to target: Int) {
    while used > target, let oldest = blocks.min(by: { $0.value.access < $1.value.access }) {
      used -= oldest.value.bytes.count
      blocks[oldest.key] = nil
    }
  }
  var snapshot: (bytes: Int, peak: Int, limit: Int) {
    lock.withLock { (used + reserved, peak, limit) }
  }
  func capacity(_ owner: UUID, budget: Int) -> (bytes: Int, limit: Int, room: Int, pressure: Bool) {
    lock.withLock {
      let lent = reservations[owner] ?? 0
      return (
        (blocks[owner]?.bytes.count ?? 0) + lent, min(limit, budget),
        max(0, min(limit - reserved, budget - lent)), limit < normal
      )
    }
  }

  /// Reserve both optional range buffers atomically. No active read is ever
  /// interrupted to satisfy a new pool limit. Release on success or failure.
  func reservePair(_ owner: UUID, budget: Int) -> Bool {
    lock.withLock {
      let size = 2 * VersionWindow.block
      guard reservations[owner] == nil, normal >= 4 << 20, limit == normal,
        size <= limit - reserved, size <= budget
      else { return false }
      if (blocks[owner]?.bytes.count ?? 0) > budget - size {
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
  func put(_ owner: UUID, path: String, entry: Entry, at: Int64, bytes: Data, budget: Int = .max) {
    lock.withLock {
      guard !bytes.isEmpty, bytes.count <= limit - reserved,
        bytes.count <= budget - (reservations[owner] ?? 0)
      else { return }
      used -= blocks.removeValue(forKey: owner)?.bytes.count ?? 0
      trim(to: limit - reserved - bytes.count)
      tick &+= 1
      blocks[owner] = Block(
        path: path, version: entry.etag, size: entry.size, offset: at, bytes: bytes, access: tick)
      used += bytes.count
      peak = max(peak, used + reserved)
    }
  }
  func get(_ owner: UUID, path: String, entry: Entry, at: Int64, count: Int) -> Data? {
    let hit: Block? = lock.withLock {
      guard let block = blocks[owner], block.size == entry.size,
        block.path.utf8.elementsEqual(path.utf8), block.version.utf8.elementsEqual(entry.etag.utf8),
        at >= block.offset, Int(at - block.offset) <= block.bytes.count - count
      else { return nil }
      tick &+= 1
      blocks[owner]?.access = tick
      return block
    }
    guard let hit else { return nil }
    if at == hit.offset && count == hit.bytes.count { return hit.bytes }
    let start = hit.bytes.startIndex + Int(at - hit.offset)
    return hit.bytes.subdata(in: start..<(start + count))
  }
}
