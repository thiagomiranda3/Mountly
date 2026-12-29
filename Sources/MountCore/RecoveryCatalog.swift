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
    fileprivate let attributes: Data?
  }

  /// Only replacement copies are eligible for export and removal here.
  /// Never include active shadow sectors, pinned originals or the journal.
  package func recoveryCopies() throws -> [RecoveryCopy] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: recoveryFolder.path) else { return [] }
    guard try plainDirectory(recoveryFolder) else { throw changed }
    var results = [RecoveryCopy]()
    for dir in try fm.contentsOfDirectory(at: recoveryFolder, includingPropertiesForKeys: nil) {
      try Task.checkCancellation()
      guard UUID(uuidString: dir.lastPathComponent) != nil, try plainDirectory(dir),
        let meta = try? DiskState.read(
          [String: String].self, from: dir.appendingPathComponent("info.plist"),
          allowLegacy: { $0["attributes"] == nil }),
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
            inode: s.st_ino, digest: digest,
            attributes: meta["attributes"].flatMap { Data(base64Encoded: $0) }))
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
    let attrs = try MacMetadata.signature(item.url)
    guard try fileDigest(item.url) == item.digest,
      item.attributes == nil || item.attributes == attrs
    else { throw changed }
    let temp = dest.deletingLastPathComponent().appendingPathComponent(
      ".Mountly-" + UUID().uuidString + ".partial")
    try FileManager.default.copyItem(at: item.url, to: temp)
    do {
      try durable(temp, item.digest)
      try MacMetadata.verifyCopy(from: item.url, to: temp)
      guard try MacMetadata.signature(item.url) == attrs else { throw changed }
      try checkCopy(item)
      try Task.checkCancellation()
      try moveExclusive(temp, dest)
      storage.fileHistory.record(
        .export, .local, path: item.path, version: item.digest.base64EncodedString())
    } catch {
      try? FileManager.default.removeItem(at: temp)
      throw error
    }
  }

  package func compareCopy(_ item: RecoveryCopy, with url: URL) throws -> RecoveryComparison {
    try checkCopy(item)
    let backup = try InspectedFile(item.url)
    guard backup.digest == item.digest else { throw changed }
    let attrs = try MacMetadata.signature(item.url)
    if let expected = item.attributes, attrs != expected { throw changed }
    let other = try InspectedFile(url)
    let same = try attrs == MacMetadata.signature(url)
    try backup.recheck(item.url)
    try other.recheck(url)
    try checkCopy(item)
    return RecoveryComparison(backup: backup, other: other, sameAttributes: same)
  }

  func requireIndependentCopy(_ item: RecoveryCopy, keeping url: URL) throws -> RecoveryComparison {
    let result = try compareCopy(item, with: url)
    var relationship: FileManager.URLRelationship = .other
    try FileManager.default.getRelationship(
      &relationship, ofDirectoryAt: directory.resolvingSymlinksInPath(),
      toItemAt: url.resolvingSymlinksInPath())
    guard result.identical, result.backup.independent(of: result.other), relationship == .other,
      try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
      result.sameAttributes
    else {
      throw Failure(
        L(
          "Preserve o backup. É necessária uma cópia local independente com os mesmos bytes e atributos do Mac."
        ))
    }
    return result
  }

  package func trashCopy(_ item: RecoveryCopy, keeping url: URL) throws {
    let result = try requireIndependentCopy(item, keeping: url)
    try checkCopy(item)
    let fm = FileManager.default
    let names = try fm.contentsOfDirectory(atPath: item.id.path)
    guard Set(names).subtracting(["info.plist", item.url.lastPathComponent, ".DS_Store"]).isEmpty
    else {
      throw changed
    }
    try Task.checkCancellation()
    try result.backup.recheck(item.url)
    try result.other.recheck(url)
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

extension EditSession {
  /// Retain both sides before an overwrite. A later Finder deletion
  /// cannot remove this snapshot. A failed upload leaves a local copy only,
  /// never an assertion that the server accepted it.
  func retainVersion(
    _ change: Change, staged: URL, digest: Data, priorSaved: Bool
  ) async throws -> (retained: UUID, previous: Data?) {
    let path = change.path
    var previousDigest: Data?
    var needPrior = change.previous != nil && !priorSaved
    if let revision = revisions[path], let id = revision.retained {
      let folder = recoveryFolder.appendingPathComponent(id.uuidString)
      var info = stat()
      if lstat(folder.path, &info) == 0 {
        let prior = folder.appendingPathComponent("local")
        guard try plainDirectory(recoveryFolder), try plainDirectory(folder),
          try fileDigest(prior) == revision.content
        else { throw changed }
        previousDigest = revision.content
        needPrior = false
      } else if errno != ENOENT {
        throw changed
      }
    }
    try reserve(incoming: change.bytes, backup: needPrior ? change.previous?.size ?? 0 : 0)
    if needPrior, let previous = change.previous {
      guard let hash = try baseline(path) else { throw changed }
      let pinned = Self.savedFile(archive, path)
      let available = revisions[path] == nil && FileManager.default.fileExists(atPath: pinned.path)
      try await preserve(path, source: nil, expected: hash, pinned: available ? pinned : nil)
      storage.refresh()
      guard try await storage.stat(path) == previous else { throw changed }
      previousDigest = hash
    }
    let retained = try await preserve(path, source: staged, expected: digest)
    return (retained, previousDigest)
  }
}
