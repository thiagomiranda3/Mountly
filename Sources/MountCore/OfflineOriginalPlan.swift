import CryptoKit
import Foundation

/// A fresh, local manifest for the initial bytes of the chosen paths.
/// Neither drafts nor names stored in a partial copy can extend the scope.
extension OfflineInventory {
  func originalPlan(
    for selection: Set<String>?, approved: EditSession.OfflinePlan,
    source: String, destination: URL
  ) throws -> FolderSnapshot {
    guard approved.ready, approved.bytes == 0, approved.storedBytes >= 0
    else { throw Failure(L("Prepare o disco para uso offline primeiro.")) }
    var builder = try OriginalPlanBuilder(destination)
    try walk(selection, includeEmpty: true) { path, entry in
      try builder.include(path, entry) { ancestor in
        guard let position = originals.index(forKey: ancestor), originals[position].value.directory,
          originals[position].key.utf8.elementsEqual(ancestor.utf8)
        else { throw FolderCopy.conflict(ancestor) }
      }
    }
    return try builder.finish(
      source: source, count: approved.storedCount, bytes: approved.storedBytes)
  }
}

/// The mounted disk and the ejected recovery browser share the same path
/// checks and receipt format. Neither takes names from an old receipt.
struct OriginalPlanBuilder {
  private let target: String
  private let prefix: Int
  private var plan = FolderSnapshot()
  private var seen = Set<String>()
  private var folders = Set<String>()
  private var nonempty = 0

  init(_ destination: URL) throws {
    guard destination.isFileURL, validComponent(destination.lastPathComponent)
    else { throw FolderCopy.conflict(destination.lastPathComponent) }
    target = destination.standardizedFileURL.path
    prefix = target.utf8.count
  }

  private mutating func add(_ path: String, directory: Bool) throws {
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

  mutating func include(
    _ path: String, _ entry: Entry, requireParent: (String) throws -> Void
  ) throws {
    try Task.checkCancellation()
    let parts = try pathParts(path)
    guard let leaf = parts.last, leaf.utf8.elementsEqual(entry.name.utf8),
      parts.joined(separator: "/").utf8.elementsEqual(path.utf8),
      prefix + path.utf8.count < 900, !entry.etag.utf8.contains(0)
    else { throw FolderCopy.conflict(path) }
    // One selected file still needs its parents, but never its siblings.
    var ancestor = path.remoteParent
    while !ancestor.isEmpty {
      try requireParent(ancestor)
      if let prior = folders.firstIndex(of: ancestor) {
        guard folders[prior].utf8.elementsEqual(ancestor.utf8) else {
          throw FolderCopy.conflict(path)
        }
        break
      }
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

  mutating func finish(source: String, count: Int, bytes: Int64) throws -> FolderSnapshot {
    guard nonempty == count, plan.bytes == bytes else {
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
