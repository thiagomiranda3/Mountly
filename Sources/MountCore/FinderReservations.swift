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

  init(profile: Profile, root: URL) {
    self.root = root
    destination = EditSession.diskTarget(profile) + (profile.allowPlain ? "/plain" : "/secure")
  }

  private func key(create: Bool) -> SymmetricKey? {
    // Keep this display hint outside the queue's contents. The updater
    // correctly blocks on every unknown file in the journal directory.
    guard let directory = CacheDirectory(root) else { return nil }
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

  private func tag(_ id: UUID, directory: String, key: SymmetricKey) -> Data {
    let message = ["Mountly/Finder/empty/1", destination, directory, id.uuidString]
      .joined(separator: "\0")
    return Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key))
  }

  func issue(_ id: UUID, directory: String) -> Data? {
    guard let key = key(create: true) else { return nil }
    return tag(id, directory: directory, key: key)
  }

  static func name(_ id: UUID, proof: Data?) -> String {
    let original = prefix + id.uuidString
    guard let proof, proof.count == 32 else { return original }
    return original + "-" + lowerHex(proof)
  }

  private func candidate(_ entry: Entry) -> Bool {
    !entry.directory && entry.size == 0
      && entry.name.utf8.count == Self.prefix.utf8.count + 36 + 1 + 64
      && entry.name.utf8.starts(with: Self.prefix.utf8)
  }

  /// A nil map means there are no verified placeholders. Do not allocate
  /// offsets for a user file that merely looks like one of our reservations.
  func offsets(_ items: [Entry], in directory: String) -> [Int]? {
    guard let first = items.firstIndex(where: candidate), let key = key(create: false) else {
      return nil
    }
    var positions: [Int]?
    for index in first..<items.count {
      let entry = items[index]
      if candidate(entry),
        let id = UUID(
          uuidString: String(
            decoding: entry.name.utf8.dropFirst(Self.prefix.utf8.count).prefix(36), as: UTF8.self)),
        entry.name.utf8.elementsEqual(
          Self.name(id, proof: tag(id, directory: directory, key: key)).utf8)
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
