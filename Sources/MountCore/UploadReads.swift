import Foundation
import Synchronization

/// Share the existing auxiliary-connection budget with S3 history. A second
/// queue is useful only if there is actually an unrelated reader waiting.
final class AuxiliaryRead: Sendable {
  private static let active = Mutex<Set<String>>([])
  private let key: String

  init?(_ p: Profile) {
    let endpoint = p.endpoint.lowercased() + ":" + String(p.port)
    guard p.bandwidth == 0,
      Self.active.withLock({ $0.count < 2 && $0.insert(endpoint).inserted })
    else { return nil }
    // A failed initializer must never run deinit with another owner's key.
    key = endpoint
  }

  deinit { _ = Self.active.withLock { $0.remove(key) } }
}

/// The writer retains its remote, caches, reservations and full transaction
/// order. Only foreground lookups and reads can take this short-lived route.
final class UploadReads: Sendable {
  let session: UInt64
  private let path: String
  private let directory: String
  private let entries: [Entry]?
  private let folderInfo: Entry?
  private let claim: String?
  private let reader = Mutex<Storage?>(nil)

  init(
    _ path: String, session: UInt64, directory: String, entries: [Entry]?, claim: String?,
    folderInfo: Entry? = nil
  ) {
    self.path = path
    self.session = session
    self.directory = directory
    self.entries = entries
    self.folderInfo = folderInfo
    self.claim = claim
  }

  func info(_ requested: String) -> Entry? {
    guard requested == directory, let folderInfo, folderInfo.directory else { return nil }
    return folderInfo
  }

  /// The last complete, pre-publication directory is for Finder only. Do
  /// not expose the brief gap between the two renames, or our own claim.
  /// No second array is allocated unless that directory is actually opened.
  func listing(_ requested: String) -> [Entry]? {
    guard requested == directory, let entries else { return nil }
    guard let claim else { return entries }
    return entries.filter { !$0.name.utf8.elementsEqual(claim.utf8) }
  }

  func allows(_ requested: String, directoryInfo: Bool = false) -> Bool {
    guard let parts = try? pathParts(requested) else { return false }
    let target = path.remoteParts
    // Treat Unicode and case aliases as the same target. Keep an exact
    // ancestor's metadata available without walking into the staged name.
    for (lhs, rhs) in zip(parts, target) {
      let value = TransferPreview.folded(lhs)
      if value != TransferPreview.folded(rhs) { return !value.hasPrefix("mountly-") }
    }
    // Only the immediate parent may contain an uncommitted temporary.
    let limit = directoryInfo ? target.count : target.count - 1
    return parts.count < limit && target.starts(with: parts)
  }

  var currentReader: Storage? { reader.withLock { $0 } }

  func connection(create: () -> Storage?) -> Storage? {
    reader.withLock {
      if $0 == nil { $0 = create() }
      return $0
    }
  }
}
