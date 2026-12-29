import CryptoKit
import Foundation

extension EditSession {
  /// Query the immutable base index, never the live volume. Limit presentation
  /// even for the largest index and do no disk I/O while filtering names.
  package func originalNames(matching filter: String) throws -> [String] {
    guard sealed else { throw unavailableOriginal }
    var list = [String]()
    for (path, item) in originalEntries where !item.directory {
      try Task.checkCancellation()
      guard filter.isEmpty || path.localizedCaseInsensitiveContains(filter) else { continue }
      list.append(path)
      if list.count == 65 { break }
    }
    return list.sorted()
  }

  private var unavailableOriginal: Failure {
    Failure(L("O original não está disponível com integridade verificável neste Mac."))
  }

  /// Export the initial server bytes, not the latest revision and not an
  /// inferred reconstruction from shadow sectors. Never fetch a missing base.
  package func exportOriginal(_ path: String, to dest: URL, in folder: LocalCopyFolder? = nil)
    throws
  {
    guard sealed, !comparing, !preparing, !publishing, let entry = originalEntries[path],
      !entry.directory, entry.size >= 0, try pathParts(path).joined(separator: "/") == path
    else { throw unavailableOriginal }
    let target = try ExportFile(dest, in: folder)
    let expected: Data
    let source: URL?
    if entry.size == 0 {
      expected = Data(SHA256.hash(data: Data()))
      source = nil
    } else {
      let pinned = Self.savedFile(archive, path)
      guard FileManager.default.fileExists(atPath: pinned.path) else { throw unavailableOriginal }
      expected = try OriginalIntegrity.digest(pinned, size: entry.size, sealed: true)
      source = pinned
    }
    try target.copy(from: source, digest: expected)
    storage.fileHistory.record(.export, .local, path: path, version: expected.base64EncodedString())
  }
}
