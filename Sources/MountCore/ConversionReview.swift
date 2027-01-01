import Foundation

extension EditSession {
  /// Conversion can erase the only timestamp difference visible to a
  /// metadata-only preview. Reuse the data hashes from mirroring. Never
  /// fetch a remote byte or treat a hint as a confirmed revision.
  struct ConversionReview: Sendable {
    let originals: [String: Entry]
    let revisions: [String: Revision]
    let container: String?
    private(set) var paths = Set<String>()

    mutating func observe(
      _ file: URL, at root: URL, item: stat, digest: Data?, matchesBase: Bool, hasSidecar: Bool
    ) throws {
      // The extra path records overflow and forces a full review.
      guard paths.count <= DraftQueue.pathLimit else { return }
      let precise = item.st_mtimespec.tv_nsec != 0
      if !precise && matchesBase && revisions.isEmpty && !hasSidecar { return }

      let visible = String(
        decoding: file.path.utf8.dropFirst(root.path.utf8.count + 1), as: UTF8.self)
      let parts = visible.remoteParts
      if let container, parts.first != container { return }
      let relative = parts.dropFirst(container == nil ? 0 : 1)
      guard !relative.isEmpty, !relative.contains(where: EditSession.excluded) else { return }
      let path = relative.joined(separator: "/")
      let previous = revisions[path]
      let projected = Stamp(
        bytes: item.st_size, time: timespec(tv_sec: item.st_mtimespec.tv_sec, tv_nsec: 0))
      guard EditSession.unchanged(projected, previous: previous, original: originals[path]) else {
        return  // Already visible with the new timestamp.
      }
      let same = previous.map { $0.content == digest } ?? matchesBase
      if !precise && same {
        let attrs = hasSidecar ? try MacMetadata.inspect(file).proof(file) : nil
        if attrs == previous?.attributes { return }
      }
      paths.insert(visible)
    }
  }

  func conversionReview() -> ConversionReview {
    ConversionReview(originals: originalEntries, revisions: revisions, container: container)
  }
}
