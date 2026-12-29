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
