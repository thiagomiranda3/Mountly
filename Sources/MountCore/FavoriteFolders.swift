import Foundation

extension Profile {
  package var favoritesKey: String {
    "favorites-" + id.uuidString + "-" + recoveryTarget("")
  }
}

extension Bridge {
  @concurrent package func favoritePath(_ path: String) async throws -> String {
    if edits != nil { return image?.container?.appendingRemote(path) ?? path }
    if !isLocal { storage.refresh() }
    return try await finderPath(path)
  }
}

package enum FavoriteFolders {
  /// Check each component off the main actor. A folder may have become a file
  /// or a symlink since it was pinned. Never follow it outside the mount.
  @concurrent package static func resolve(_ relative: String, under root: URL) async throws -> URL {
    let parts = try pathParts(relative)
    let unavailable = Failure(L("A pasta favorita mudou ou está indisponível."), 404)
    guard !parts.isEmpty, parts.joined(separator: "/") == relative else { throw unavailable }
    var info = stat()
    guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw unavailable }
    let device = info.st_dev
    var url = root
    for part in parts {
      try Task.checkCancellation()
      url = url.appendingPathComponent(part, isDirectory: true)
      guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_mode & S_IFMT == S_IFDIR
      else { throw unavailable }
    }
    return url
  }
}
