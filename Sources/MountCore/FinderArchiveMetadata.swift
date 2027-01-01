import CryptoKit
import Foundation

extension FinderLocks.File {
  /// ditto can produce a 120-byte empty AppleDouble in __MACOSX
  /// even when the source has no tags, FinderInfo or resource fork.
  /// Match every byte, including the zeroes and both descriptors.
  /// This is only used to explain a refused cleanup. It never grants
  /// permission to remove, replace, hide or rename a server item.
  private static let emptyArchiveRecord: Data = {
    var body = Data(count: 120)
    body[1] = 5
    body[2] = 0x16
    body[3] = 7
    body[5] = 2
    body.replaceSubrange(8..<24, with: "Mac OS X        ".utf8)
    body[25] = 2
    body[29] = 9
    body[33] = 50
    body[37] = 70
    body[41] = 2
    body[45] = 120
    body.replaceSubrange(84..<88, with: "ATTR".utf8)
    body[95] = 120
    body[99] = 120
    return Data(SHA256.hash(data: body))
  }()

  func isEmptyArchiveRecord(
    at target: String, session current: UInt64, now: ContinuousClock.Instant = .now
  ) -> Bool {
    guard let start = extractedAt, start <= now, now - start < .seconds(60), session == current,
      !transient, !initial, origin == .written, !entry.directory, entry.size == 120,
      target == path, let name = target.remoteName, name == entry.name,
      name.hasPrefix("._"), name.hasSuffix("__"), name.utf8.count > 4,
      parent(target).split(separator: "/").contains("__MACOSX")
    else { return false }
    return digest == Self.emptyArchiveRecord
  }
}
