import Foundation

/// An observation of two files, never an authorization to overwrite either.
/// The folder and session come from the listing, not from the later click.
struct ComparisonPair: Sendable {
  struct File: Sendable {
    let folder: ComparisonFolder
    let node: CopyNode?
    let generation: UInt64
    let entry: Entry

    var repeated: Bool {
      guard case .remote(let storage, _) = folder else { return false }
      return !entry.versioned && storage.profile.kind != .demo
    }

    func checkParent() throws {
      try Task.checkCancellation()
      guard !entry.directory, entry.etag != "unsupported", entry.size >= 0,
        validComponent(entry.name)
      else { throw FolderComparison.changed }
      switch folder {
      case .local(let url):
        guard let node, let state = try FolderCopy.info(url),
          state.st_mode & S_IFMT == S_IFDIR, CopyNode(state) == node
        else { throw FolderComparison.changed }
      case .remote(let storage, _):
        try storage.checkReadSession(generation)
      }
    }

    func validate() async throws {
      try checkParent()
      let current: Entry
      switch folder {
      case .local(let url):
        current = try ComparisonFolder.localEntry(url.appendingPathComponent(entry.name))
      case .remote(let storage, let path):
        let key = path.appendingRemote(entry.name)
        let resolved = try await storage.resolvedFile(key, fresh: true)
        guard resolved.path.utf8.elementsEqual(key.utf8) else { throw FolderComparison.changed }
        current = resolved.entry
      }
      guard current.matchesExactly(entry) else { throw FolderComparison.changed }
      try checkParent()
    }

    func digest() async throws -> Data {
      try checkParent()
      let hash: Data
      switch folder {
      case .local(let url):
        hash = try fileDigest(url.appendingPathComponent(entry.name), noLinks: true) { state in
          ComparisonFolder.localEntry(entry.name, state).matchesExactly(entry)
        }
      case .remote(let storage, let path):
        hash = try await storage.comparisonDigest(
          path.appendingRemote(entry.name), entry: entry, session: generation)
      }
      try checkParent()
      return hash
    }
  }

  let source: File
  let target: File

  func identical() async throws -> Bool {
    try source.checkParent()
    try target.checkParent()
    guard source.entry.size == target.entry.size else { throw FolderComparison.changed }
    try await source.validate()
    let left = try await source.digest()
    try await target.validate()
    let right = try await target.digest()
    // Without a strong version, bracket the opposite read. Repeating
    // the first read immediately would miss a same-stamp edit on that
    // side while the other server is still returning its bytes.
    if target.repeated, try await target.digest() != right { throw FolderComparison.changed }
    if source.repeated, try await source.digest() != left { throw FolderComparison.changed }
    try await target.validate()
    try await source.validate()
    try target.checkParent()
    return left == right
  }
}
