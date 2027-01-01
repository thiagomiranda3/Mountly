import CryptoKit
import Foundation

/// A placeholder must be preserved on the server even if a different writer
/// filled it during the rename. Only project our own *still empty* reservations
/// out of Finder listings. Never use this hint as authority to change anything.
struct FinderReservations: Sendable {
  static let prefix = ".Mountly-empty-"
  static let attribute = "io.github.thiagomiranda3.Mountly.finder-reservations-v1"
  private let root: URL
  private let destination: String
  private let volume: Data

  init(profile: Profile, root: URL) {
    self.root = root
    destination = EditSession.diskTarget(profile) + (profile.allowPlain ? "/plain" : "/secure")
    volume = Data(SHA256.hash(data: Data(destination.utf8)))
  }

  private func key(_ directory: CacheDirectory, create: Bool) -> SymmetricKey? {
    // Keep this display hint outside the queue's contents. The updater
    // correctly blocks on every unknown file in the journal directory.
    return withExtendedLifetime(directory) {
      var data = Data(count: 32)
      func read() -> (Int, Int32) {
        data.withUnsafeMutableBytes { bytes in
          let n = fgetxattr(directory.fd, Self.attribute, bytes.baseAddress, bytes.count, 0, 0)
          return (n, errno)
        }
      }
      let (n, error) = read()
      if n == data.count { return SymmetricKey(data: data) }
      guard create, n == -1, error == ENOATTR else { return nil }
      let fresh = SymmetricKey(size: .bits256)
      // Only one first writer wins. Never replace a malformed marker.
      let inserted = fresh.withUnsafeBytes {
        fsetxattr(directory.fd, Self.attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
      }
      if inserted == 0 { return fresh }
      guard read().0 == data.count else { return nil }
      return SymmetricKey(data: data)
    }
  }

  private func legacy(_ id: UUID, directory: String, key: SymmetricKey) -> Data {
    let message = ["Mountly/Finder/empty/1", destination, directory, id.uuidString]
      .joined(separator: "\0")
    return Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key))
  }

  private func tag(_ id: UUID, folder: Data, key: SymmetricKey) -> Data {
    let message = Data("Mountly/Finder/empty/2\0".utf8) + folder + Data(id.uuidString.utf8)
    return Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
  }

  private func context(_ path: String, create: Bool) -> (SymmetricKey, Data)? {
    guard let base = CacheDirectory(root) else { return nil }
    return withExtendedLifetime(base) {
      guard let key = key(base, create: create),
        let folders = FinderReservationFolders.load(base.fd, key: key)
      else { return nil }
      return (key, folders.identity(path, on: volume))
    }
  }

  func issue(_ id: UUID, directory: String) -> Data? {
    guard let (key, folder) = context(directory, create: true) else { return nil }
    return tag(id, folder: folder, key: key)
  }

  func relocated(_ path: String, to target: String) {
    guard let base = CacheDirectory(root), let key = key(base, create: false) else { return }
    withExtendedLifetime(base) {
      FinderReservationFolders.record(path, to: target, on: volume, fd: base.fd, key: key)
    }
  }

  static func name(_ id: UUID, proof: Data?) -> String {
    let original = prefix + id.uuidString
    guard let proof, proof.count == 32 else { return original }
    return original + "-" + lowerHex(proof)
  }

  static func candidate(_ entry: Entry) -> Bool {
    !entry.directory && entry.size == 0
      && entry.name.utf8.count == Self.prefix.utf8.count + 36 + 1 + 64
      && entry.name.utf8.starts(with: Self.prefix.utf8)
  }

  func visible(_ items: [Entry], in directory: String) -> [Entry] {
    guard let offsets = offsets(items, in: directory) else { return items }
    return offsets.map { items[$0] }
  }

  /// A nil map means there are no verified placeholders. Do not allocate
  /// offsets for a user file that merely looks like one of our reservations.
  func offsets(_ items: [Entry], in directory: String) -> [Int]? {
    guard let first = items.firstIndex(where: Self.candidate),
      let (key, folder) = context(directory, create: false)
    else {
      return nil
    }
    var positions: [Int]?
    for index in first..<items.count {
      let entry = items[index]
      if Self.candidate(entry),
        let id = UUID(
          uuidString: String(
            decoding: entry.name.utf8.dropFirst(Self.prefix.utf8.count).prefix(36), as: UTF8.self)),
        entry.name.utf8.elementsEqual(Self.name(id, proof: tag(id, folder: folder, key: key)).utf8)
          || entry.name.utf8.elementsEqual(
            Self.name(id, proof: legacy(id, directory: directory, key: key)).utf8)
      {
        if positions == nil {
          var visible = [Int]()
          visible.reserveCapacity(items.count - 1)
          visible.append(contentsOf: 0..<index)
          positions = visible
        }
      } else {
        positions?.append(index)
      }
    }
    return positions
  }
}
