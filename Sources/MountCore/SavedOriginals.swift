import Foundation

extension EditSession {
  /// Only consult the session index and the private originals store. Opening
  /// a Finder window must never read from a mounted volume or the server.
  package func savedOriginals(_ paths: [String]) -> [String] {
    guard sealed, paths.count <= 256 else { return [] }
    var saved = [String]()
    for path in paths {
      if Task.isCancelled { break }
      guard let index = originalEntries.index(forKey: path),
        originalEntries[index].key.utf8.elementsEqual(path.utf8)
      else { continue }
      let entry = originalEntries[index].value
      guard !entry.directory else { continue }
      if entry.size == 0
        || OriginalIntegrity.present(Self.savedFile(archive, path), size: entry.size)
      {
        saved.append(path)
      }
    }
    return saved
  }
}
