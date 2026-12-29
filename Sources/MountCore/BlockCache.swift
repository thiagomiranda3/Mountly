import CryptoKit
import Foundation
import Synchronization

/// Optional, process-wide byte budget. Called only from the I/O queues.
/// An unavailable, damaged, or purged cache is always a miss.
package final class BlockCache: @unchecked Sendable {
  package static let shared = BlockCache(
    root: URL.cachesDirectory.appendingPathComponent("io.github.thiagomiranda3.Mountly/blocks"))
  struct Record {
    let size: Int
    var accessed: UInt64
    var reused = false
    var confirmed: CopyStamp?
  }
  let root: URL
  private let lock = NSLock()
  private let active = Atomic<UInt64>(0)
  private var generation: UInt64 = 0
  private var anchor: CopyNode?
  private var location: CacheLocation?
  private var retryAfter: UInt64 = 0
  private let retry = Atomic<UInt64>(0)
  private var maxBytes = 0, used = 0
  private var reserve: Int64 = 0
  private var lifetime: TimeInterval = 0
  private var records = [String: Record]()
  private var loaded = false
  private let maxEntries = 8192
  init(root: URL) { self.root = root }
  private static func digest(_ bytes: Data) -> String {
    lowerHex(SHA256.hash(data: bytes))
  }
  static func key(profile: Profile, path: String, entry: Entry, at: Int64, count: Int) -> String? {
    guard profile.kind == .s3 || profile.kind == .dav, entry.versioned
    else { return nil }
    let components = [
      profile.id.uuidString, profile.kind.rawValue, profile.endpoint, String(profile.port),
      profile.destinationUser, profile.region, profile.bucket, profile.root, path, entry.etag,
      String(entry.size), String(at), String(count), profile.allowPlain ? "plain" : "secure",
    ]
    return digest(Data(components.joined(separator: "\0").utf8))
  }
  private func reset() {
    records.removeAll()
    loaded = false
    used = 0
  }

  private func directory(create: Bool = false) -> CacheDirectory? {
    if let location {
      guard retryAfter == 0 || DispatchTime.now().uptimeNanoseconds >= retryAfter else {
        return nil
      }
      guard let directory = location.openDirectory() else {
        reset()
        retryAfter = DispatchTime.now().uptimeNanoseconds &+ 2_000_000_000
        activate()
        return nil
      }
      if retryAfter != 0 {
        retryAfter = 0
        retry.store(0, ordering: .releasing)
      }
      return directory
    }
    if create && anchor == nil {
      try? FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    guard let directory = CacheDirectory(root, matching: anchor) else { return nil }
    anchor = directory.node
    return directory
  }

  private func load(_ directory: CacheDirectory) -> Bool {
    if loaded { return true }
    let complete = directory.scan { name, size in
      guard records[name] == nil else { return }
      records[name] = Record(size: size, accessed: 0)
      used += size
      if records.count > maxEntries * 2 { evict(in: directory, to: maxBytes) }
    }
    guard complete else {
      reset()
      return false
    }
    loaded = true
    return true
  }

  private func activate() {
    generation &+= 1
    retry.store(retryAfter, ordering: .releasing)
    active.store(maxBytes > 0 && (loaded || location != nil) ? generation : 0, ordering: .releasing)
  }

  package func configure(
    bytes: Int, reserveBytes: Int64 = 0, lifetime: TimeInterval = 0,
    location: CacheLocation? = nil
  ) {
    lock.withLock {
      active.store(0, ordering: .releasing)
      defer { activate() }
      if location != self.location {
        reset()
        self.location = location
        anchor = nil
      }
      retryAfter = 0
      maxBytes = max(0, bytes)
      reserve = max(0, reserveBytes)
      self.lifetime = max(0, lifetime)
      // Do not spin up removable storage at launch. Only a read, an
      // explicit purge or a request for its status may consult the disk.
      if location != nil {
        reset()
        return
      }
      guard maxBytes > 0, let directory = directory(create: true), load(directory) else {
        reset()
        return
      }
      evict(in: directory, to: maxBytes)
    }
  }

  @discardableResult package func purge() -> Bool {
    lock.withLock {
      active.store(0, ordering: .releasing)
      defer { activate() }
      retryAfter = 0
      guard let directory = directory() else {
        guard location == nil else { return false }
        var info = stat()
        return anchor == nil && lstat(root.path, &info) < 0 && errno == ENOENT
      }
      guard load(directory) else { return false }
      evict(in: directory, to: 0, items: 0)
      return used == 0
    }
  }

  package var byteCount: Int { lock.withLock { used } }
  var reservedSpace: Int64 { lock.withLock { reserve } }
  var ticket: UInt64? {
    let value = active.load(ordering: .acquiring)
    guard value != 0 else { return nil }
    let deadline = retry.load(ordering: .acquiring)
    if deadline > 0 && DispatchTime.now().uptimeNanoseconds < deadline { return nil }
    return value
  }
  var enabled: Bool { ticket != nil }

  /// A mount notification only removes the retry delay. It never opens
  /// a file, scans a directory or treats a matching path as confirmation.
  package func reconsiderVolume() {
    guard retry.load(ordering: .acquiring) != 0 else { return }
    lock.withLock {
      retryAfter = 0
      retry.store(0, ordering: .releasing)
    }
  }

  private func prepare() -> CacheDirectory? {
    guard let directory = directory() else { return nil }
    if !loaded {
      guard load(directory) else { return nil }
      evict(in: directory, to: maxBytes)
    }
    return directory
  }

  private func evict(in directory: CacheDirectory, to limit: Int, items: Int? = nil) {
    let cap = items ?? maxEntries
    if used <= limit && records.count <= cap { return }
    // Segmented LRU. A sequential miss stream should not evict a recently
    // reused working set. Give at most half the bytes and slots to that set,
    // so a large read or an old hit cannot pin the whole cache. Promote only
    // on a verified hit and forget promotions on restart, with no touch I/O.
    let oldest = records.sorted { $0.value.accessed < $1.value.accessed }
    var protected = Set<String>()
    var remaining = maxBytes / 2
    if limit > 0 && cap > 0 {
      for (key, record) in oldest.reversed() where record.reused {
        if record.size <= remaining, protected.count < maxEntries / 2 {
          protected.insert(key)
          remaining -= record.size
        } else {
          records[key]?.reused = false
        }
      }
    }
    for pass in [false, true] {
      for (key, record) in oldest where protected.contains(key) == pass {
        guard directory.remove(key, size: record.size, confirmed: record.confirmed) else {
          continue
        }
        forget(key)
        if used <= limit && records.count <= cap { return }
      }
    }
  }
  func get(_ key: String, count: Int, ticket: UInt64? = nil) -> Data? {
    lock.withLock {
      guard maxBytes > 0, ticket == nil || ticket == generation,
        (0...(16 << 20)).contains(count),
        !loaded || records[key]?.size == count + 32,
        let directory = prepare(), records[key]?.size == count + 32
      else { return nil }
      guard let block = directory.read(key, count: count) else {
        if directory.missing(key) { forget(key) } else { records[key]?.reused = false }
        return nil
      }
      if lifetime > 0 {
        let age = Date().timeIntervalSince1970 - Double(block.stamp.modified.seconds)
        if age < 0 || age >= lifetime {
          if directory.remove(key, size: count + 32, confirmed: block.stamp) { forget(key) }
          return nil
        }
      }
      records[key]?.confirmed = block.stamp
      records[key]?.reused = true
      records[key]?.accessed = DispatchTime.now().uptimeNanoseconds
      return block.data
    }
  }

  private func forget(_ key: String) {
    if let old = records.removeValue(forKey: key) { used -= old.size }
  }

  func put(_ data: Data, for key: String, ticket: UInt64? = nil) {
    lock.withLock {
      let bytes = data.count + 32
      guard ticket == nil || ticket == generation,
        maxBytes >= bytes, bytes >= 4096, data.count <= 16 << 20,
        CacheDirectory.validKey(key), let directory = prepare(),
        directory.missing(key), directory.hasRoom(for: bytes, reserve: reserve)
      else { return }
      forget(key)
      if records.count >= maxEntries {
        evict(in: directory, to: maxBytes, items: maxEntries * 7 / 8)
      }
      if used > maxBytes - bytes {
        evict(in: directory, to: max(0, maxBytes - max(maxBytes / 8, bytes)))
      }
      guard records.count < maxEntries, used <= maxBytes - bytes,
        let stamp = directory.insert(data, key: key)
      else { return }
      used += bytes
      records[key] = Record(
        size: bytes, accessed: DispatchTime.now().uptimeNanoseconds, confirmed: stamp)
    }
  }
}
