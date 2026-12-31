import Foundation

/// Only the ancestors and names of reviewed objects matter. An unrelated
/// sibling can be added without invalidating this observation.
struct S3ReviewTree: Sendable {
  let groups: [String: [String: String]]

  init(_ keys: some Sequence<String>) throws {
    var groups = [String: [String: String]]()
    for key in keys {
      try Task.checkCancellation()
      var path = key
      while let leaf = path.remoteName {
        let parent = path.remoteParent
        let folded = TransferPreview.folded(leaf)
        if let prior = groups[parent]?[folded] {
          guard prior.utf8.elementsEqual(leaf.utf8) else { throw FolderComparison.changed }
          break
        }
        groups[parent, default: [:]][folded] = leaf
        path = parent
      }
    }
    self.groups = groups
  }
}

enum S3BatchObservation: Sendable {
  case file(Entry)
  case marker(Data)
}

extension Storage {
  func confirmS3Batch(
    _ completed: [String: S3BatchObservation], session token: UInt64,
    control: DownloadControl, exclusiveRoot root: String? = nil
  ) async throws {
    try checkSession(token)
    // Check the exact name and all ancestors. One fresh listing per
    // directory also catches new case aliases without scanning all
    // siblings again for every uploaded file.
    let groups = try S3ReviewTree(completed.keys).groups
    self.refresh()
    for (parent, children) in groups {
      try await control.checkpoint()
      let observed = try await self.reviewedChildren(parent, session: token)
      // An ordinary selection permits unrelated siblings. A new vault
      // must account for the entire tree below its private, fresh root.
      if let root, parent == root || parent.hasPrefix(root + "/") {
        guard observed.count == children.count else { throw FolderComparison.changed }
      }
      var found = 0
      for (offset, current) in observed.enumerated() {
        if offset.isMultiple(of: 256) { try await control.checkpoint() }
        guard let name = children[TransferPreview.folded(current.name)] else { continue }
        guard name.utf8.elementsEqual(current.name.utf8) else { throw FolderComparison.changed }
        let key = parent.appendingRemote(name)
        switch completed[key] {
        case .file(let expected):
          guard current.matchesExactly(expected) else { throw FolderComparison.changed }
        case .marker(let stamp):
          try await control.checkpoint()
          guard current.directory, try await self.markerProof(key, session: token) == stamp
          else { throw FolderComparison.changed }
          if root != nil {
            guard try await reviewedChildren(key, session: token).isEmpty else {
              throw FolderComparison.changed
            }
          }
        case nil:
          guard current.directory else { throw FolderComparison.changed }
        }
        found += 1
      }
      guard found == children.count else { throw FolderComparison.changed }
    }
    try checkSession(token)
  }
}

extension Storage {
  /// Each PUT is conditional on absence. The source identity and digest
  /// must match the sealed local review before sending a single byte.
  func publishS3Addition(
    _ key: String, file: URL, source: Entry, digest: Data?, under parent: String,
    session token: UInt64, reporter: UploadReporter?
  ) async throws -> S3BatchObservation {
    if source.directory {
      guard digest == nil else { throw FolderComparison.changed }
      try await apply(
        .mkdir, to: key, session: token, reviewedParent: parent, reviewedSource: source)
      return .marker(try await markerProof(key, session: token))
    }
    guard let digest, digest.count == 32,
      let published = try await apply(
        .put(file, nil), to: key, expected: digest, session: token,
        progress: reporter, reviewedParent: parent, reviewedSource: source),
      published.versioned, published.size == source.size
    else { throw FolderComparison.changed }
    return .file(published)
  }
}
