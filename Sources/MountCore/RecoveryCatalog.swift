import Foundation

extension EditSession {
  package struct RecoveryCopy: Identifiable, Sendable {
    package let id: URL
    package let url: URL
    package let path: String
    package let local: Bool
    package let bytes: Int64
    package let time: Date
    fileprivate let inode: ino_t
    fileprivate let digest: Data
  }

  /// Only replacement copies are eligible for export and removal here.
  /// Never include active shadow sectors, pinned originals or the journal.
  package func recoveryCopies() throws -> [RecoveryCopy] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: recoveryFolder.path) else { return [] }
    var results = [RecoveryCopy]()
    for dir in try fm.contentsOfDirectory(at: recoveryFolder, includingPropertiesForKeys: nil) {
      try Task.checkCancellation()
      guard UUID(uuidString: dir.lastPathComponent) != nil, try plainDirectory(dir),
        let data = try? Data(contentsOf: dir.appendingPathComponent("info.plist")),
        let meta = try? PropertyListDecoder().decode([String: String].self, from: data),
        let path = meta["path"], let stamp = meta["date"],
        let value = meta["digest"], let digest = Data(base64Encoded: value), digest.count == 32,
        let time = ISO8601DateFormatter().date(from: stamp)
      else { continue }
      for name in ["local", "server"] {
        let url = dir.appendingPathComponent(name)
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { continue }
        results.append(
          RecoveryCopy(
            id: dir, url: url, path: path, local: name == "local", bytes: s.st_size, time: time,
            inode: s.st_ino, digest: digest))
      }
    }
    return results.sorted { $0.time > $1.time }
  }
  private func plainDirectory(_ url: URL) throws -> Bool {
    var s = stat()
    return lstat(url.path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR
  }

  private func checkCopy(_ item: RecoveryCopy) throws {
    var s = stat()
    guard !comparing, !preparing, !publishing, try plainDirectory(recoveryFolder),
      try plainDirectory(item.id),
      item.id.deletingLastPathComponent().resolvingSymlinksInPath().path
        == recoveryFolder.resolvingSymlinksInPath().path,
      item.url.deletingLastPathComponent().resolvingSymlinksInPath().path
        == item.id.resolvingSymlinksInPath().path,
      lstat(item.url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG,
      s.st_ino == item.inode, s.st_size == item.bytes
    else { throw changed }
  }

  package func exportCopy(_ item: RecoveryCopy, to dest: URL) throws {
    try checkCopy(item)
    guard dest.isFileURL, !FileManager.default.fileExists(atPath: dest.path) else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    guard try fileDigest(item.url) == item.digest else { throw changed }
    try FileManager.default.copyItem(at: item.url, to: dest)
    guard try fileDigest(dest) == item.digest else { throw changed }
  }

  package func trashCopy(_ item: RecoveryCopy) throws {
    try checkCopy(item)
    let fm = FileManager.default
    let names = try fm.contentsOfDirectory(atPath: item.id.path)
    guard Set(names).subtracting(["info.plist", item.url.lastPathComponent, ".DS_Store"]).isEmpty
    else {
      throw changed
    }
    try fm.trashItem(at: item.id, resultingItemURL: nil)
  }

  static func requireFreeSpace(_ available: Int64?, incoming: Int64, backup: Int64) throws {
    guard let available else { return }
    let reserve: Int64 = 64 << 20
    guard incoming >= 0, backup >= 0, available >= reserve,
      incoming <= available - reserve, backup <= available - reserve - incoming
    else { throw Failure(L("Espaço insuficiente no Mac."), 507) }
  }
  func reserve(incoming: Int64, backup: Int64) throws {
    let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity
    try Self.requireFreeSpace(free.map(Int64.init), incoming: incoming, backup: backup)
  }
}
