import Foundation

extension Journal {
  static var unavailable: Failure {
    Failure(L("Não foi possível ler a pasta de recuperação."), 507)
  }

  /// A missing directory is normal before the first upload. Access errors,
  /// unexpected files or redirected directories are not proof of an empty queue.
  private static func present(_ folder: URL) throws -> Bool {
    try checkedDirectory(at: folder.path) != nil
  }

  static func checkedDirectory(at path: String) throws -> stat? {
    var info = stat()
    guard lstat(path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw unavailable
    }
    guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
      access(path, R_OK | X_OK) == 0
    else { throw unavailable }
    return info
  }

  static func checkDirectory(_ folder: URL) throws {
    let profile = folder.deletingLastPathComponent()
    guard try present(profile.deletingLastPathComponent()), try present(profile),
      try present(folder)
    else { throw unavailable }
  }

  static func prepareDirectory(for id: UUID, base: URL) throws {
    let fm = FileManager.default
    let attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    if try !present(base) {
      try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: attrs)
    }
    guard try present(base) else { throw unavailable }
    let directory = base.appendingPathComponent(id.uuidString, isDirectory: true)
    if try !present(directory) {
      // Independent uploads may create the profile directory concurrently.
      guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw unavailable }
    }
    guard try present(directory) else { throw unavailable }
  }

  package static func pending(
    _ id: UUID, base: URL = root, includeDates: Bool = false
  ) throws -> [URL] {
    let directory = base.appendingPathComponent(id.uuidString, isDirectory: true)
    guard try present(base), try present(directory) else { return [] }
    do {
      let files = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: includeDates ? [.creationDateKey] : nil)
      // User-hidden journals still own the only local copy of some edits.
      // Ignore only Finder's own regular metadata file.
      return files.filter { item in
        guard item.lastPathComponent == ".DS_Store" else { return true }
        var info = stat()
        return lstat(item.path, &info) != 0 || info.st_mode & S_IFMT != S_IFREG
      }
    } catch { throw unavailable }
  }
}
