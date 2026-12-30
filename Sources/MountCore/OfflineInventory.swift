import Foundation

/// An immutable view of the original layout. Both the names in the
/// dictionary and the directory arrays share the existing image's storage.
/// A preview performs no remote lookup and never opens the user's drafts.
struct OfflineInventory: Sendable {
  let originals: [String: Entry]
  let directories: [LocalImage.Directory]?
  let revisions: [String: EditSession.Revision]
  let archive: URL

  private var invalid: Failure { Failure(L("O disco de edição não está disponível.")) }
  private var unknown: Failure { Failure(L("Selecione arquivos ou pastas do índice original.")) }

  /// A directory can be selected together with any of its descendants.
  /// Match complete path components and count an extent only once.
  private func scan(
    _ selection: Set<String>?, control: DownloadControl? = nil,
    stored: (Int32, String, stat) throws -> Void = { _, _, _ in },
    missing: (String, Int64) throws -> Void
  ) throws {
    try Task.checkCancellation()
    try control?.checkCancelled()
    var initial = stat()
    guard lstat(archive.path, &initial) == 0 else { throw invalid }
    try CheckedDirectory.withDirectory(archive, initial: initial) { handle in
      // A newly opened disk with strong versions often has no originals
      // at all. Prove this with two independent scans. If there is even
      // one entry, use exact lookups relative to the pinned directory.
      let empty =
        selection == nil && originals.count >= 512 && revisions.isEmpty
        && (try? CheckedDirectory(archive, maxEntries: 0).verified().isEmpty) == true
      try visit(
        selection, control: control, handle: handle, empty: empty, stored: stored, missing: missing)
    }
  }

  private func visit(
    _ selection: Set<String>?, control: DownloadControl?, handle: Int32, empty: Bool,
    stored: (Int32, String, stat) throws -> Void,
    missing: (String, Int64) throws -> Void
  ) throws {
    func checkpoint() throws {
      if let control { try control.checkCancelled() } else { try Task.checkCancellation() }
    }
    try checkpoint()
    func check(_ path: String, _ entry: Entry) throws {
      try checkpoint()
      guard !entry.directory, entry.size != 0 else { return }
      guard entry.size > 0 else { throw invalid }
      if empty {
        try missing(path, entry.size)
        return
      }
      var s = stat()
      if fstatat(handle, EditSession.savedName(path), &s, AT_SYMLINK_NOFOLLOW) != 0 {
        guard errno == ENOENT, revisions[path] == nil else { throw invalid }
        try missing(path, entry.size)
      } else if (s.st_mode & S_IFMT) != S_IFREG || s.st_size != entry.size {
        throw Failure(L("Cópia local incompleta.") + " " + path)
      } else {
        try stored(handle, path, s)
      }
    }

    try walk(selection, checkpoint: checkpoint, check)
  }

  /// An estimate needs only payloads. An export also needs the original
  /// empty files and folders, with precisely the same selection boundaries.
  func walk(
    _ selection: Set<String>?, includeEmpty: Bool = false,
    checkpoint: () throws -> Void = { try Task.checkCancellation() },
    _ check: (String, Entry) throws -> Void
  ) throws {
    try checkpoint()
    guard let selection else {
      for (path, entry) in originals { try check(path, entry) }
      return
    }
    guard !selection.isEmpty else { throw unknown }
    var folders = Set<String>()
    for path in selection {
      try checkpoint()
      guard let entry = originals[path] else { throw unknown }
      if entry.directory { folders.insert(path) }
    }
    // Images store parents before their children. Keep only the
    // directory decisions (at most 4,096), never a second file index.
    var covered = [String: Bool]()
    func included(_ directory: String) throws -> Bool {
      var current = directory
      while !current.isEmpty {
        if let result = covered[current] {
          if current != directory { covered[directory] = result }
          return result
        }
        if folders.contains(current) {
          covered[directory] = true
          return true
        }
        try checkpoint()
        current = current.remoteParent
      }
      covered[directory] = false
      return false
    }
    for selected in selection {
      try checkpoint()
      guard let position = originals.index(forKey: selected) else { throw unknown }
      // Finder may present a canonically equivalent spelling. Always
      // recover the exact stored key before referring to local originals.
      let (path, entry) = originals[position]
      if includeEmpty || !entry.directory, try folders.isEmpty || !included(path.remoteParent) {
        try check(path, entry)
      }
    }
    guard !folders.isEmpty else { return }
    guard let directories else { throw invalid }
    var matched = 0
    for directory in directories {
      try checkpoint()
      guard directory.path != "/", try included(directory.path) else { continue }
      if folders.contains(directory.path) { matched += 1 }
      for item in directory.items {
        try checkpoint()
        guard includeEmpty || (!item.directory && item.size != 0) else { continue }
        let path = directory.path.appendingRemote(item.name)
        guard let index = originals.index(forKey: path),
          originals[index].key.utf8.elementsEqual(path.utf8), originals[index].value == item
        else { throw invalid }
        try check(path, item)
      }
    }
    guard matched == folders.count else { throw invalid }
  }

  func missing(selection: Set<String>? = nil, control: DownloadControl? = nil) throws -> [String] {
    var items = [String]()
    try scan(selection, control: control) { path, _ in items.append(path) }
    return items
  }

  /// Cap retained paths even when a saved folder contains 100,000 files.
  func preload(selection: Set<String>) throws -> OfflinePreload {
    var plan = OfflinePreload()
    try scan(selection) { path, _ in
      guard let entry = originals[path] else { throw invalid }
      plan.include(path, entry: entry)
    }
    return plan
  }

  func orderedMissing(selection: Set<String>?, control: DownloadControl) throws -> [String] {
    var paths = try missing(selection: selection, control: control)
    var comparisons = 0
    try paths.sort {
      comparisons += 1
      if comparisons.isMultiple(of: 1024) { try control.checkCancelled() }
      return $0 < $1
    }
    try control.checkCancelled()
    return paths
  }

  struct Totals {
    var count = 0
    var bytes: Int64 = 0
    var storedCount = 0
    var storedBytes: Int64 = 0

    mutating func add(_ size: Int64, present: Bool) throws {
      guard size > 0, size <= Int64.max - (present ? storedBytes : bytes) else {
        throw Failure(L("O disco de edição não está disponível."))
      }
      if present {
        storedCount += 1
        storedBytes += size
      } else {
        count += 1
        bytes += size
      }
    }
  }

  /// Only an approved preparation needs an array of missing paths.
  func estimate(selection: Set<String>?) throws -> EditSession.OfflinePlan {
    var totals = Totals()
    if selection == nil, let partial = try sparseTotals() {
      totals = partial
    } else {
      try scan(
        selection, stored: { _, _, info in try totals.add(info.st_size, present: true) }
      ) { _, size in try totals.add(size, present: false) }
    }
    let free = try archive.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity
    return EditSession.OfflinePlan(
      count: totals.count, bytes: totals.bytes, available: free.map(Int64.init),
      storedCount: totals.storedCount, storedBytes: totals.storedBytes)
  }

  /// Reuse the exact scope and pinned directory used by the space estimate.
  /// No path array or file data survives the current check.
  func audit(
    selection: Set<String>?, plan: EditSession.OfflinePlan,
    progress: (EditSession.OfflineAudit) throws -> Void
  ) throws -> EditSession.OfflineAudit {
    guard plan.ready, plan.storedCount > 0, plan.storedBytes > 0 else { throw invalid }
    var files = 0
    var bytes: Int64 = 0
    try scan(
      selection,
      stored: { handle, path, state in
        guard files < plan.storedCount, state.st_size <= plan.storedBytes - bytes else {
          throw invalid
        }
        do {
          try OriginalIntegrity.audit(
            EditSession.savedFile(archive, path), in: handle, observed: state
          ) { length in
            bytes += Int64(length)
            try progress(.init(files: files, bytes: bytes))
          }
        } catch is CancellationError { throw CancellationError() } catch {
          throw Failure(
            L(
              "Não foi possível confirmar o original local e seus blocos. Preserve a pasta de edição."
            ) + "\n" + path)
        }
        files += 1
      }
    ) { path, _ in
      throw Failure(L("Cópia local incompleta.") + " " + path)
    }
    try Task.checkCancellation()
    guard files == plan.storedCount, bytes == plan.storedBytes else { throw invalid }
    return .init(files: files, bytes: bytes)
  }
}
