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

  private static func regularMetadata(_ item: URL) -> Bool {
    var info = stat()
    return lstat(item.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
  }

  static func pendingItem(_ name: String, in directory: URL) -> Bool {
    name != ".DS_Store" || !regularMetadata(directory.appendingPathComponent(name))
  }

  /// Check live state, never the UI count. Stop on the first candidate
  /// without creating URLs or fetching attributes for the other journals.
  package static func hasPending(_ id: UUID, base: URL = root) throws -> Bool {
    try hasStoredFiles(id, base: base, matching: pendingItem)
  }

  static func hasStoredFiles(
    _ id: UUID, base: URL, matching: (String, URL) throws -> Bool
  ) throws -> Bool {
    try Task.checkCancellation()
    let directory = base.appendingPathComponent(id.uuidString, isDirectory: true)
    guard let rootInfo = try checkedDirectory(at: base.path) else { return false }
    if let folderInfo = try checkedDirectory(at: directory.path),
      try CheckedDirectory.contains(
        directory, initial: folderInfo,
        matching: {
          try matching($0, directory)
        })
    {
      return true
    }
    guard let now = try checkedDirectory(at: base.path),
      CopyNode(now) == CopyNode(rootInfo)
    else { throw unavailable }
    return false
  }

  @concurrent package static func inspectPending(_ id: UUID, base: URL = root) async throws -> Bool
  {
    // Neither a large recovery page nor a long-running local export should
    // hold up this short check.
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try hasPending(id, base: base)
    }
  }

  /// Only for the menu. Destructive actions and automatic publishing
  /// still inspect the actual journal independently of displayed totals.
  static func displayCount(_ id: UUID, base: URL = root) throws -> Int {
    let directory = base.appendingPathComponent(id.uuidString, isDirectory: true)
    guard let rootInfo = try checkedDirectory(at: base.path),
      let folderInfo = try checkedDirectory(at: directory.path)
    else { return 0 }
    let count = try CheckedDirectory.count(directory, initial: folderInfo) { name in
      pendingItem(name, in: directory)
    }
    guard let current = try checkedDirectory(at: base.path), CopyNode(current) == CopyNode(rootInfo)
    else { throw unavailable }
    return count
  }

  static let finderLimit = 512

  /// Keep Finder's existing display budget without materializing URLs
  /// for every upload. Absence from this preview never authorizes a write.
  static func previewForFinder(
    _ id: UUID, base: URL = root, visit: (URL) throws -> Void
  ) throws {
    try Task.checkCancellation()
    let directory = base.appendingPathComponent(id.uuidString, isDirectory: true)
    guard let rootInfo = try checkedDirectory(at: base.path),
      let folderInfo = try checkedDirectory(at: directory.path)
    else { return }
    var visited = 0
    try CheckedDirectory.preview(directory, initial: folderInfo) { name in
      try Task.checkCancellation()
      guard pendingItem(name, in: directory) else { return true }
      try visit(directory.appendingPathComponent(name, isDirectory: true))
      visited += 1
      return visited < finderLimit
    }
    guard let current = try checkedDirectory(at: base.path), CopyNode(current) == CopyNode(rootInfo)
    else { throw unavailable }
  }

  /// A single row in a healthy journal is small. Keep anomalously large
  /// or redirected databases out of badge requests. They stay available
  /// to manual recovery and still count as pending for every safety check.
  package static func finderMarks(
    _ storage: Storage, generation: UInt64, base: URL = root,
    report: (String, Bool) -> Void
  ) throws {
    let profile = storage.profile
    try storage.checkSession(generation)
    guard profile.canWrite else { return }
    try previewForFinder(profile.id, base: base) { folder in
      try storage.checkSession(generation)
      var info = stat()
      guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == geteuid(),
        lstat(folder.appendingPathComponent("journal.sqlite", isDirectory: false).path, &info) == 0,
        info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
        info.st_size > 0, info.st_size <= 1 << 20,
        let item = try? PendingUpload(folder: folder), item.path.utf8.count <= 4096,
        item.matches(profile)
      else { return }
      report(item.path, item.state == "conflict" || item.possibleEdit)
    }
    try storage.checkSession(generation)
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
        item.lastPathComponent != ".DS_Store" || !regularMetadata(item)
      }
    } catch { throw unavailable }
  }
}
