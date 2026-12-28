import CryptoKit
import Foundation

/// Optional, process-wide byte budget. Called only from the I/O queues.
/// An unavailable, damaged, or purged cache is always a miss.
package final class BlockCache: @unchecked Sendable {
  package static let shared = BlockCache(
    root: URL.cachesDirectory.appendingPathComponent("io.github.thiagomiranda3.Mountly/blocks"))
  struct Record {
    let size: Int
    var accessed: UInt64
  }
  let root: URL
  private let lock = NSLock()
  private var maxBytes = 0, used = 0
  private var reserve: Int64 = 0
  private var lifetime: TimeInterval = 0
  private var records = [String: Record]()
  private var loaded = false
  private let maxEntries = 8192
  init(root: URL) { self.root = root }
  private static func digest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  private static func checksum(_ bytes: Data, key: String) -> SHA256.Digest {
    var hash = SHA256()
    hash.update(data: Data(key.utf8))
    hash.update(data: bytes)
    return hash.finalize()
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
  private func load() {
    if loaded { return }
    loaded = true
    let fm = FileManager.default
    try? fm.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard
      let files = try? fm.contentsOfDirectory(
        at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
    else { return }
    for file in files
    where file.lastPathComponent.count == 64 && file.lastPathComponent.allSatisfy(\.isHexDigit) {
      guard let meta = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
        meta.isRegularFile == true, let size = meta.fileSize, size <= (16 << 20) + 32
      else { continue }
      records[file.lastPathComponent] = Record(size: size, accessed: 0)
      used += size
      if records.count > maxEntries * 2 { evict(to: maxBytes) }
    }
  }
  package func configure(bytes: Int, reserveBytes: Int64 = 0, lifetime: TimeInterval = 0) {
    lock.withLock {
      maxBytes = max(0, bytes)
      reserve = max(0, reserveBytes)
      self.lifetime = max(0, lifetime)
      if maxBytes > 0 {
        load()
        evict(to: maxBytes)
      } else {
        records.removeAll()
        loaded = false
        used = 0
      }
    }
  }
  package func purge() {
    lock.withLock {
      load()
      evict(to: 0, items: 0)
    }
  }
  package var byteCount: Int { lock.withLock { used } }
  var enabled: Bool { lock.withLock { maxBytes > 0 } }
  private func evict(to limit: Int, items: Int? = nil) {
    let cap = items ?? maxEntries
    if used <= limit && records.count <= cap { return }
    for (key, record) in records.sorted(by: { $0.value.accessed < $1.value.accessed }) {
      let url = root.appendingPathComponent(key)
      // Never remove a directory that replaced a cache file.
      if unlink(url.path) != 0 && errno != ENOENT { continue }
      records[key] = nil
      used -= record.size
      if used <= limit && records.count <= cap { break }
    }
  }
  func get(_ key: String, count: Int) -> Data? {
    lock.withLock {
      guard maxBytes > 0, (0...(16 << 20)).contains(count),
        records[key]?.size == count + 32
      else { return nil }
      let file = root.appendingPathComponent(key)
      let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { return nil }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? handle.close() }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_size == count + 32
      else { return nil }
      if lifetime > 0 {
        let age = Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)
        if age < 0 || age >= lifetime {
          if unlink(file.path) == 0 {
            used -= count + 32
            records[key] = nil
          }
          return nil
        }
      }
      guard let encoded = try? handle.read(upToCount: count + 32), encoded.count == count + 32
      else { return nil }
      let bytes = encoded.prefix(count)
      guard encoded.suffix(32).elementsEqual(Self.checksum(bytes, key: key)) else { return nil }
      records[key]?.accessed = DispatchTime.now().uptimeNanoseconds
      return bytes
    }
  }
  func put(_ data: Data, for key: String) {
    lock.withLock {
      let bytes = data.count + 32
      guard maxBytes >= bytes, bytes >= 4096, data.count <= 16 << 20,
        key.utf8.count == 64, key.allSatisfy(\.isHexDigit)
      else { return }
      if reserve > 0 {
        guard
          let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity, Int64(free) - Int64(bytes) >= reserve
        else { return }
      }
      if records.count >= maxEntries { evict(to: maxBytes, items: maxEntries * 7 / 8) }
      if used + bytes > maxBytes { evict(to: max(0, maxBytes - max(maxBytes / 8, bytes))) }
      guard records.count < maxEntries, used + bytes <= maxBytes else { return }
      let url = root.appendingPathComponent(key)
      var encoded = data
      encoded.append(contentsOf: Self.checksum(data, key: key))
      do {
        try encoded.write(to: url, options: .atomic)
        used += bytes - (records[key]?.size ?? 0)
        records[key] = Record(size: bytes, accessed: DispatchTime.now().uptimeNanoseconds)
      } catch {}
    }
  }
}
