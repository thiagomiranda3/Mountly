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
      trim(to: limit)
    }
  }
  private func trim(to target: Int) {
    while used > target, let oldest = blocks.min(by: { $0.value.access < $1.value.access }) {
      used -= oldest.value.bytes.count
      blocks[oldest.key] = nil
    }
  }
  var snapshot: (bytes: Int, peak: Int, limit: Int) { lock.withLock { (used, peak, limit) } }
  func remove(_ owner: UUID) {
    lock.withLock { used -= blocks.removeValue(forKey: owner)?.bytes.count ?? 0 }
  }
  func put(_ owner: UUID, path: String, entry: Entry, at: Int64, bytes: Data) {
    lock.withLock {
      guard !bytes.isEmpty, bytes.count <= limit else { return }
      used -= blocks.removeValue(forKey: owner)?.bytes.count ?? 0
      trim(to: limit - bytes.count)
      tick &+= 1
      blocks[owner] = Block(
        path: path, version: entry.etag, size: entry.size, offset: at, bytes: bytes, access: tick)
      used += bytes.count
      peak = max(peak, used)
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
