import CryptoKit
import Foundation

/// A fresh, local manifest for the initial bytes of the chosen paths.
/// Neither drafts nor names stored in a partial copy can extend the scope.
extension OfflineInventory {
  func originalPlan(
    for selection: Set<String>?, approved: EditSession.OfflinePlan,
    source: String, destination: URL
  ) throws -> FolderSnapshot {
    guard approved.ready, approved.bytes == 0, approved.storedBytes >= 0,
      destination.isFileURL, validComponent(destination.lastPathComponent)
    else { throw Failure(L("Prepare o disco para uso offline primeiro.")) }

    let target = destination.standardizedFileURL.path
    let prefix = target.utf8.count
    var plan = FolderSnapshot()
    var seen = Set<String>()
    var folders = Set<String>()
    var nonempty = 0

    func add(_ path: String, directory: Bool) throws {
      if directory, let prior = folders.firstIndex(of: path) {
        guard folders[prior].utf8.elementsEqual(path.utf8) else { throw FolderCopy.conflict(path) }
        return
      }
      guard seen.insert(TransferPreview.folded(path)).inserted else {
        throw FolderCopy.conflict(path)
      }
      guard seen.count <= 200_000 else { throw OfflineVersionReport.tooLarge }
      if directory { folders.insert(path) }
    }

    try walk(selection, includeEmpty: true) { path, entry in
      try Task.checkCancellation()
      let parts = try pathParts(path)
      guard let leaf = parts.last, leaf.utf8.elementsEqual(entry.name.utf8),
        parts.joined(separator: "/").utf8.elementsEqual(path.utf8),
        prefix + path.utf8.count < 900, !entry.etag.utf8.contains(0)
      else { throw FolderCopy.conflict(path) }
      // One selected file still needs its parents, but never its siblings.
      var ancestor = path.remoteParent
      while !ancestor.isEmpty {
        guard let position = originals.index(forKey: ancestor), originals[position].value.directory,
          originals[position].key.utf8.elementsEqual(ancestor.utf8)
        else { throw FolderCopy.conflict(path) }
        if folders.contains(ancestor) { break }
        try add(ancestor, directory: true)
        ancestor = ancestor.remoteParent
      }
      try add(path, directory: entry.directory)
      guard !entry.directory else { return }
      guard entry.size >= 0, entry.size <= Int64.max - plan.bytes else {
        throw OfflineVersionReport.tooLarge
      }
      if entry.size > 0 { nonempty += 1 }
      plan.bytes += entry.size
      plan.files.append(.init(relative: path, entry: entry))
    }
    guard nonempty == approved.storedCount, plan.bytes == approved.storedBytes else {
      throw Failure(L("O disco de edição não está disponível."))
    }
    // Parent paths sort before descendants. Keep receipt order stable
    // across process launches, dictionary seeds and Finder spellings.
    var comparisons = 0
    func less(_ a: String, _ b: String) throws -> Bool {
      comparisons += 1
      if comparisons.isMultiple(of: 1024) { try Task.checkCancellation() }
      return a.utf8.lexicographicallyPrecedes(b.utf8)
    }
    plan.directories += try folders.sorted(by: less)
    try plan.files.sort { try less($0.relative, $1.relative) }

    var identity = SHA256()
    func bind(_ value: String) {
      identity.update(data: Data(value.utf8))
      identity.update(data: Data([0]))
    }
    bind("Mountly-local-originals-1")
    bind(source)
    bind(target)
    bind(String(plan.directories.count))
    for directory in plan.directories {
      try Task.checkCancellation()
      bind(directory)
    }
    for file in plan.files {
      try Task.checkCancellation()
      bind(file.relative)
      bind(String(file.entry.size))
      bind(file.entry.etag)
      bind(String(file.entry.modified.timeIntervalSinceReferenceDate.bitPattern))
    }
    plan.identity = Data(identity.finalize())
    return plan
  }
}
