import CryptoKit
import Foundation
import Synchronization

/// Data.write(.atomic) can be followed by DELETE(._name) while the
/// replacement is still open. Only this precise operation may retain a
/// verified AppleDouble next to the displaced original. Never unlink it.
final class FinderAtomicCompanion: Sendable {
  struct Witness: Sendable {
    let entry: Entry
    let digest: Data
  }

  let document: String
  let backup: String
  let path: String
  let archive: String
  let original: Data
  let published: Data
  let witness: Witness?
  private let taken = Mutex(false)

  static func sidecar(_ path: String) -> String? {
    guard let name = path.remoteName, !name.hasPrefix("._") else { return nil }
    return parent(path).appendingRemote("._" + name)
  }

  static func main(_ path: String) -> String? {
    guard let name = path.remoteName, name.hasPrefix("._"), name.count > 2 else { return nil }
    let main = String(name.dropFirst(2))
    guard main != ".", main != "..", !main.hasPrefix("._") else { return nil }
    return parent(path).appendingRemote(main)
  }

  /// A missing or unrecognized sidecar still needs a negative receipt.
  /// A file arriving after MOVE cannot inherit permission to be displaced.
  init?(
    document: String, backup: String, original: Data, published: Data, witness: Witness?
  ) {
    guard let path = Self.sidecar(document), let archive = Self.sidecar(backup),
      parent(document).utf8.elementsEqual(parent(backup).utf8), document != backup,
      backup.remoteName?.hasPrefix("Mountly-backup-") == true,
      original.count == 32, published.count == 32
    else { return nil }
    self.document = document
    self.backup = backup
    self.path = path
    self.archive = archive
    self.original = original
    self.published = published
    self.witness = witness
  }

  /// Never accept an unrelated object which merely has a ._ prefix.
  /// Recognize the two descriptors produced by this Mac, including the
  /// exact end of the resource fork. The full bytes are retained verbatim.
  static func recognizes(_ data: Data, size: Int64) -> Bool {
    guard data.count >= 50, size >= 82 else { return false }
    let b = [UInt8](data.prefix(50))
    func int(_ i: Int) -> Int64 {
      Int64(b[i]) << 24 | Int64(b[i + 1]) << 16 | Int64(b[i + 2]) << 8 | Int64(b[i + 3])
    }
    return int(0) == 0x0005_1607 && int(4) == 0x0002_0000
      && b[8..<24].elementsEqual("Mac OS X        ".utf8) && b[24] == 0 && b[25] == 2
      && int(26) == 9 && int(30) == 50 && int(34) >= 32
      && int(38) == 2 && int(42) == 50 + int(34) && int(42) + int(46) == size
  }

  static func inspect(
    _ path: String, entry: Entry?, remote: Remote, session: Storage.ReadSession,
    versions: FinderVersions, check: () throws -> Void
  ) throws -> Witness? {
    guard let entry, !entry.directory, entry.size >= 82, let name = path.remoteName,
      entry.name.utf8.elementsEqual(name.utf8)
    else { return nil }
    let read = try versions.reviewed(path, entry: entry, session: session.generation)
    try check()
    let count = entry.size <= 128 << 10 ? Int(entry.size) : 50
    let head = try remote.read(path, entry: entry, at: 0, count: count)
    guard recognizes(head, size: entry.size) else { return nil }
    let hash = Data(SHA256.hash(data: head))
    let digest: Data
    if entry.size == count && read?.ranges.isEmpty != false {
      digest = hash
    } else {
      let probe = DigestTransfer.RangeProof(range: 0..<Int64(count), digest: hash)
      digest = try remote.publicationDigest(
        path, entry: entry, verifying: [probe] + (read?.ranges ?? []),
        reading: session, check: check)
    }
    if let read, read.digest != digest { throw FinderVersions.documentChanged }
    return Witness(entry: entry, digest: digest)
  }

  func claim(_ requested: String) throws -> Witness {
    try taken.withLock { used in
      guard !used, path == requested, let witness else { throw Storage.deleteBlocked }
      used = true
      return witness
    }
  }

  /// Refuse to associate attributes with another version if either the
  /// new document or the displaced original has changed in the meantime.
  func verifyPair(
    remote: Remote, session: Storage.ReadSession, lookup: (String) throws -> Entry?,
    check: () throws -> Void
  ) throws {
    for (key, expected) in [(backup, original), (document, published)] {
      try check()
      guard let entry = try lookup(key), !entry.directory, let name = key.remoteName,
        entry.name.utf8.elementsEqual(name.utf8),
        try remote.publicationDigest(key, entry: entry, reading: session, check: check) == expected
      else { throw FinderVersions.documentChanged }
    }
  }
}
