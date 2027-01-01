import CryptoKit
import Foundation
import Synchronization

/// Local display hints for signed empty reservations. A confirmed directory
/// rename reassigns two identifiers, regardless of the number of descendants.
/// No names, user contents, listing requests or idle work.
struct FinderReservationFolders {
  static let attribute = "io.github.thiagomiranda3.Mountly.finder-folders-v1"
  static let limit = 512
  private static let writes = Mutex(())
  private static let scope = Data("Mountly/Finder/folders/1\0".utf8)
  private static let width = SHA256.Digest.byteCount
  private static let recordSize = width * 2

  // Keep the verified bytes sorted by address. A lookup reads the path's
  // ancestors without allocating two Data objects per historical record.
  private var entries = Data()

  init() {}
  private init(entries: Data) { self.entries = entries }

  private func position(_ address: Data) -> (offset: Int, found: Bool) {
    var lower = 0
    var upper = entries.count / Self.recordSize
    while lower < upper {
      let mid = (lower + upper) / 2
      let offset = mid * Self.recordSize
      let current = entries[offset..<(offset + Self.width)]
      if current == address { return (offset, true) }
      if current.lexicographicallyPrecedes(address) {
        lower = mid + 1
      } else {
        upper = mid
      }
    }
    return (lower * Self.recordSize, false)
  }

  private subscript(_ address: Data) -> Data {
    get {
      let (offset, found) = position(address)
      guard found else { return address }
      return entries.subdata(in: (offset + Self.width)..<(offset + Self.recordSize))
    }
    set {
      let (offset, found) = position(address)
      let end = found ? offset + Self.recordSize : offset
      entries.replaceSubrange(offset..<end, with: address + newValue)
    }
  }

  private static func child(_ name: String, of parentID: Data) -> Data {
    var hash = SHA256()
    hash.update(data: parentID)
    hash.update(data: Data(name.utf8))
    return Data(hash.finalize())
  }

  func identity(_ path: String, on volume: Data) -> Data {
    var current = volume
    for name in path.remoteParts {
      let address = Self.child(name, of: current)
      current = self[address]
    }
    return current
  }

  private func address(_ path: String, on volume: Data) -> Data? {
    guard let name = path.remoteName else { return nil }
    return Self.child(name, of: identity(parent(path), on: volume))
  }

  mutating func relocate(_ path: String, to target: String, on volume: Data) -> Bool {
    // Drop stale hints as a unit. Evicting only the source half of a
    // relocation could give two current paths the same identity.
    if entries.count / Self.recordSize + 2 > Self.limit { entries.removeAll(keepingCapacity: true) }
    guard !path.utf8.starts(with: (target + "/").utf8),
      !target.utf8.starts(with: (path + "/").utf8),
      let source = address(path, on: volume), let end = address(target, on: volume),
      source != end
    else { return false }
    self[end] = self[source]
    self[source] = Data(SHA256.hash(data: Data(UUID().uuidString.utf8)))
    return true
  }

  static func load(_ fd: Int32, key: SymmetricKey) -> Self? {
    let size = fgetxattr(fd, attribute, nil, 0, 0, 0)
    if size == -1 && errno == ENOATTR { return Self() }
    guard size > width, size <= width + limit * recordSize,
      (size - width).isMultiple(of: recordSize)
    else { return nil }
    var bytes = Data(count: size)
    let count = bytes.withUnsafeMutableBytes {
      fgetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0)
    }
    let records = bytes.dropLast(width)
    guard count == size,
      HMAC<SHA256>.isValidAuthenticationCode(
        bytes.suffix(width), authenticating: scope + records, using: key)
    else { return nil }
    return Self(entries: records)
  }

  static func record(
    _ path: String, to target: String, on volume: Data, fd: Int32, key: SymmetricKey
  ) {
    // No network calls in this critical section. A conflict with a different
    // process or an unavailable hint may reveal a marker, never hide data.
    writes.withLock { _ in
      guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
      defer { flock(fd, LOCK_UN) }
      guard var folders = load(fd, key: key), folders.relocate(path, to: target, on: volume)
      else { return }
      var payload = folders.entries
      let proof = HMAC<SHA256>.authenticationCode(for: scope + payload, using: key)
      payload.append(contentsOf: proof)
      _ = payload.withUnsafeBytes {
        fsetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0)
      }
    }
  }
}
