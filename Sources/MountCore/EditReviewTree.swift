import Foundation

extension EditSession {
  /// Copy-on-write references to the original entries and the last published
  /// revisions. Traversal itself can neither publish nor acknowledge a draft.
  struct ReviewTree: Sendable {
    let root: URL
    let mount: URL?
    let container: String?
    let device: dev_t
    let originalEntries: [String: Entry]
    let revisions: [String: Revision]
    var hfs = false
    var exFATDates = false
    #if DEBUG
      var duringScan: (@Sendable (URL) throws -> Void)?
    #endif
  }

  /// Shared by the batch prefilter and individual metadata checks.
  static func unchanged(_ stamp: Stamp, previous: Revision?, original: Entry?, hfs: Bool = false)
    -> Bool
  {
    guard let old = previous?.remote ?? original, !old.directory else { return false }
    if let previous { return previous.local == stamp }
    if hfs {
      return stamp.seconds == HFSFormat.unixTime(old.modified) && stamp.nanos == 0
        && stamp.bytes == old.size
    }
    // The synthetic exFAT directory timestamps use two-second UTC units.
    return stamp.seconds == ExFAT.unixTime(old.modified) && stamp.nanos == 0
      && stamp.bytes == old.size
  }

  nonisolated func candidate(
    _ path: String, _ s: stat, url: URL, force: Bool, previous: Revision?, original: Entry?,
    hfs: Bool, exFATDates: Bool
  ) throws -> Change? {
    guard (s.st_mode & S_IFMT) == S_IFREG else { throw invalid }
    if hfs { try Self.requireIndependent(s) }
    let stamp = Stamp(s)
    let old = previous?.remote ?? original
    guard old?.directory != true else { throw changed }
    if !force,
      Self.unchanged(stamp, previous: previous, original: original, hfs: hfs && !exFATDates)
    {
      return nil
    }
    return Change(
      path: path, isNew: old == nil, stamp: stamp, previous: old, inode: s.st_ino,
      session: identity, metadata: try MacMetadata.inspect(url)
    )
  }

  /// Enumeration always uses two checked passes, including for display.
  /// Only the caller that requests content comparison provides that step.
  nonisolated func collectChanges(
    _ tree: ReviewTree, force: Bool, firstOnly: Bool, hints previewHints: [String: UUID]? = nil,
    inspect: (Change, URL) throws -> Change?
  ) throws -> [Change] {
    #if DEBUG
      var duringScan = tree.duringScan
    #endif
    func reviewNames(_ folder: URL, parent: String? = nil) throws -> [String] {
      let captured = try CheckedDirectory(folder, device: tree.device, forReview: true)
      #if DEBUG
        if let action = duringScan {
          duringScan = nil
          try action(folder)
        }
      #endif
      let names = try captured.verifiedForReview(ignoring: Self.auxiliary)
      // Only a menu preview may skip individual lookup. Ejection checks,
      // comparisons and publication never rely on this shortcut.
      guard let parent, let previewHints, !force, !firstOnly, names.count >= 128 else {
        return names
      }
      return try captured.previewCandidates(among: names) { name, bytes, time in
        let path = parent.appendingRemote(name)
        let visible = tree.container.map { $0.appendingRemote(path) } ?? path
        guard previewHints[visible] == nil else { return false }
        return Self.unchanged(
          Stamp(bytes: bytes, time: time), previous: tree.revisions[path],
          original: tree.originalEntries[path], hfs: tree.hfs && !tree.exFATDates)
      }
    }
    if let container = tree.container, let mount = tree.mount,
      try reviewNames(mount).contains(where: {
        $0 != container && !Self.excluded($0)
      })
    {
      throw Failure(
        L("Mova os arquivos da raiz para a pasta virtual de arquivos e revise novamente."))
    }
    let hints = previewHints ?? drafts.paths
    var pending = [("", tree.root)]
    var result = [Change]()
    while let (parent, folder) = pending.popLast() {
      try Task.checkCancellation()
      let names = try reviewNames(folder, parent: parent)
      for (index, name) in names.enumerated() {
        if index.isMultiple(of: 64) { try Task.checkCancellation() }
        guard !Self.excluded(name) else { continue }
        let path = parent.appendingRemote(name)
        // An unspecified directory hint makes Foundation perform a redundant lookup.
        let url = folder.appendingPathComponent(name, isDirectory: false)
        let s = try checkedInfo(url, on: tree.device)
        if (s.st_mode & S_IFMT) == S_IFDIR {
          pending.append((path, folder.appendingPathComponent(name, isDirectory: true)))
          continue
        }
        let visible = tree.container.map { $0.appendingRemote(path) } ?? path
        guard
          let item = try candidate(
            path, s, url: url, force: force || hints[visible] != nil,
            previous: tree.revisions[path], original: tree.originalEntries[path], hfs: tree.hfs,
            exFATDates: tree.exFATDates)
        else { continue }
        try Task.checkCancellation()
        guard let change = try inspect(item, url) else { continue }
        if firstOnly { return [change] }
        result.append(change)
      }
    }
    try Task.checkCancellation()
    result.sort { $0.path < $1.path }
    try Task.checkCancellation()
    return result
  }
}
