import Foundation

/// A private observation of one new encrypted tree. Unlike a Finder
/// listing, a trailing slash here denotes a physical, zero-byte marker.
/// A marker with descendants is not an empty folder.
struct S3VaultListing: Sendable {
  let root: String
  let limit: Int
  private(set) var entries = [String: Entry]()
  private(set) var parents = Set<String>()
  private(set) var cursor = ""
  private var tokens = Set<Data>()
  private var tokenBytes = 0
  private(set) var finished = false

  init(_ root: String, limit: Int = VaultCatalog.maxEntries + 1) throws {
    guard validComponent(root), (1...(VaultCatalog.maxEntries + 1)).contains(limit) else {
      throw FolderComparison.changed
    }
    self.root = root
    self.limit = limit
  }

  #if DEBUG
    @TaskLocal static var pageLimit: Int?
  #endif

  var pageSize: Int {
    let size = min(1000, limit - entries.count + 1)
    #if DEBUG
      if let maximum = Self.pageLimit { return min(size, maximum) }
    #endif
    return size
  }

  mutating func append(_ page: [Entry], next: String) throws {
    guard !finished, page.count <= pageSize, page.count <= limit - entries.count,
      next.utf8.count <= 8192
    else { throw FolderComparison.changed }
    if !next.isEmpty {
      tokenBytes += next.utf8.count
      guard !page.isEmpty, page.count < limit - entries.count, tokenBytes <= 1 << 20,
        tokens.insert(Data(next.utf8)).inserted
      else { throw FolderComparison.changed }
    }
    for entry in page {
      try Task.checkCancellation()
      let raw = entry.name
      let marker = raw.hasSuffix("/")
      let relative = marker ? String(raw.dropLast()) : raw
      let parts = relative.remoteParts
      guard !entry.directory, entry.versioned, entry.modified != .distantPast,
        marker ? entry.size == 0 : entry.size > 0,
        !relative.isEmpty, relative.utf8.count <= 1023,
        parts.count <= VaultCatalog.maxDepth, parts.allSatisfy(VaultInventory.encryptedName),
        parts.joined(separator: "/").utf8.elementsEqual(relative.utf8), let leaf = parts.last
      else { throw FolderComparison.changed }
      let key = root.appendingRemote(relative)
      guard entries[key] == nil, !parents.contains(key) else { throw FolderComparison.changed }
      var ancestor = key.remoteParent
      while ancestor != root && parents.insert(ancestor).inserted {
        guard entries[ancestor] == nil else { throw FolderComparison.changed }
        ancestor = ancestor.remoteParent
      }
      guard entries.count + parents.count < VaultCatalog.maxEntries + 1 else {
        throw FolderComparison.changed
      }
      entries[key] = Entry(
        name: leaf, directory: marker, size: entry.size, modified: entry.modified, etag: entry.etag)
    }
    cursor = next
    finished = next.isEmpty
  }

  func require(_ expected: [String: S3BatchObservation], adding new: String? = nil) throws {
    guard finished, entries.count == expected.count + (new == nil ? 0 : 1) else {
      throw FolderComparison.changed
    }
    if let new {
      guard expected[new] == nil, entries[new]?.directory == false else {
        throw FolderComparison.changed
      }
    }
    for (key, observed) in entries where key != new {
      switch expected[key] {
      case .file(let file):
        guard !observed.directory, observed.matchesExactly(file) else {
          throw FolderComparison.changed
        }
      case .marker:
        guard observed.directory else { throw FolderComparison.changed }
      case nil: throw FolderComparison.changed
      }
    }
  }

  /// Match the normal reviewed writer. The nearest known ancestor must
  /// exist and the first new child must be absent as both file and prefix.
  func requireVacancy(_ path: String, under parent: String) throws {
    guard finished, parent == root || parents.contains(parent),
      path.utf8.starts(with: (parent + "/").utf8), entries[parent] == nil
    else { throw FolderComparison.changed }
    let suffix = String(decoding: path.utf8.dropFirst(parent.utf8.count + 1), as: UTF8.self)
    let parts = suffix.remoteParts
    guard let component = parts.first, parts.allSatisfy(VaultInventory.encryptedName),
      parts.joined(separator: "/").utf8.elementsEqual(suffix.utf8)
    else { throw FolderComparison.changed }
    let key = parent.appendingRemote(component)
    guard entries[key] == nil, !parents.contains(key) else { throw FolderComparison.changed }
  }

  /// Preserve the case-insensitive namespace check on the mounted root.
  /// A recursive query for "A/" alone would overlook siblings "A" and "a/".
  func requireRoot(in siblings: [Entry]) throws {
    let folded = TransferPreview.folded(root)
    var found = false
    for item in siblings where TransferPreview.folded(item.name) == folded {
      guard !found, item.name.utf8.elementsEqual(root.utf8), item.directory else {
        throw FolderComparison.changed
      }
      found = true
    }
    guard found else { throw FolderComparison.changed }
  }

  static func read(
    _ root: String, from storage: Storage, session: UInt64, limit: Int, control: DownloadControl
  ) async throws -> Self {
    try await control.checkpoint()
    var tree = try Self(root, limit: limit)
    storage.refresh()
    try tree.requireRoot(in: await storage.reviewedChildren("", session: session))
    repeat {
      try await control.checkpoint()
      let (page, token) = try await storage.vaultPage(
        root, token: tree.cursor, limit: tree.pageSize, session: session)
      try tree.append(page, next: token)
    } while !tree.finished
    try storage.checkReadSession(session)
    return tree
  }
}

/// Only new, small, nested vault prefixes benefit from a full-tree
/// lookup at each PUT. Beyond this window the writer keeps its ordinary
/// path checks, avoiding a quadratic scan of a large vault. The final
/// independent review always covers the whole tree.
package struct S3VaultWriteScope: Sendable {
  let root: String
  private let prior: [String: S3BatchObservation]

  init?(root: String, prior: [String: S3BatchObservation], path: String) {
    guard !prior.isEmpty, prior.count < 64,
      path.utf8.starts(with: (root + "/").utf8), path.remoteParent != root
    else { return nil }
    self.root = root
    self.prior = prior
  }

  func checked(
    using remote: Remote, siblings: [Entry], adding path: String? = nil,
    check: () throws -> Void
  ) throws -> S3VaultListing {
    var listing = try S3VaultListing(root, limit: prior.count + (path == nil ? 0 : 1))
    try listing.requireRoot(in: siblings)
    repeat {
      try check()
      let (page, next) = try remote.vaultPage(root, token: listing.cursor, limit: listing.pageSize)
      try listing.append(page, next: next)
    } while !listing.finished
    try check()
    try listing.require(prior, adding: path)
    return listing
  }
}
