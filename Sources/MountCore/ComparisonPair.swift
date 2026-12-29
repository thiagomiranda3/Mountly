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

    func digest(observe: (@Sendable (Int64) -> Void)?) async throws -> Data {
      try checkParent()
      let hash: Data
      switch folder {
      case .local(let url):
        let report: (@Sendable (Double) -> Void)?
        if let observe {
          report = { fraction in
            guard fraction >= 0, fraction < 1 else { return }
            observe(Int64(fraction * Double(entry.size)))
          }
        } else {
          report = nil
        }
        hash = try fileDigest(
          url.appendingPathComponent(entry.name), noLinks: true, progress: report
        ) { state in
          ComparisonFolder.localEntry(entry.name, state).matchesExactly(entry)
        }
      case .remote(let storage, let path):
        hash = try await storage.comparisonDigest(
          path.appendingRemote(entry.name), entry: entry, session: generation, observe: observe)
      }
      try checkParent()
      return hash
    }
  }

  let source: File
  let target: File

  func identical() async throws -> Bool {
    let result = try await compare(inBatch: false)
    guard result != .uncertain else { throw FolderComparison.changed }
    return result == .identical
  }

  /// A batch checks the whole tree before and after all reads. Local
  /// descriptors and remote sessions still need checking on each access.
  func compare(
    inBatch: Bool, progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> ContentReport.Outcome {
    try source.checkParent()
    try target.checkParent()
    let size = source.entry.size
    guard size == target.entry.size else { throw FolderComparison.changed }
    if progress != nil { _ = try cost() }
    func digest(_ file: File, _ pass: Int64) async throws -> Data {
      guard let progress else { return try await file.digest(observe: nil) }
      let start = pass * size
      let hash = try await file.digest { bytes in progress(start + bytes) }
      progress(start + size)
      return hash
    }
    if !inBatch { try await source.validate() }
    let left = try await digest(source, 0)
    if !inBatch { try await target.validate() }
    let right = try await digest(target, 1)
    // Bracket the opposite read without increasing the request count.
    // Read the entire pair before classifying a weak result as uncertain.
    var stable = true
    if target.repeated, try await digest(target, 2) != right { stable = false }
    if source.repeated, try await digest(source, target.repeated ? 3 : 2) != left { stable = false }
    if !inBatch {
      try await target.validate()
      try await source.validate()
    }
    try source.checkParent()
    try target.checkParent()
    if !stable { return .uncertain }
    return left == right ? .identical : .different
  }
}
