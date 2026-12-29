import CryptoKit
import Foundation

extension EditSession {
  /// Query the immutable base index, never the live volume. Limit presentation
  /// even for the largest index and do no disk I/O while filtering names.
  package func originalNames(matching filter: String) async throws -> [String] {
    guard sealed else { throw unavailableOriginal }
    return try await Self.findOriginals(originalEntries, matching: filter)
  }

  @concurrent private static func findOriginals(
    _ entries: [String: Entry], matching filter: String
  ) async throws -> [String] {
    var list = [String]()
    for (path, item) in entries where !item.directory {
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
    async throws
  {
    guard sealed, !comparing, !preparing, !publishing, let entry = originalEntries[path],
      !entry.directory, entry.size >= 0, try pathParts(path).joined(separator: "/") == path
    else { throw unavailableOriginal }
    let source = entry.size > 0 ? Self.savedFile(archive, path) : nil
    let unavailable = unavailableOriginal
    try await RecoveryIO.readCopy(on: recoveryWorker) {
      let target = try ExportFile(dest, in: folder)
      let expected: Data
      if let source {
        guard FileManager.default.fileExists(atPath: source.path) else { throw unavailable }
        expected = try OriginalIntegrity.digest(source, size: entry.size, sealed: true)
      } else {
        expected = Data(SHA256.hash(data: Data()))
      }
      try target.copy(from: source, digest: expected)
      self.storage.fileHistory.record(
        .export, .local, path: path, version: expected.base64EncodedString())
    }
  }
}
