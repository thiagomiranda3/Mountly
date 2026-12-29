import Foundation

extension EditSession {
  package struct RecoveryCopy: Identifiable, Sendable {
    package let id: URL
    package let url: URL
    package let path: String
    package let local: Bool
    package let bytes: Int64
    package let time: Date
    fileprivate let owner: UUID
    fileprivate let folder: CopyNode
    fileprivate let file: CopyNode
    fileprivate let receipt: CopyStamp
    fileprivate let digest: Data
    fileprivate let attributes: Data?
  }

  /// Only replacement copies are eligible. Never turn an ambiguous folder
  /// into two actions with the same ID, or mistake a broken record for absence.
  nonisolated func recoveryEntry(_ dir: URL, dates: ISO8601DateFormatter) throws -> RecoveryCopy? {
    try Task.checkCancellation()
    #if DEBUG
      try RecoveryPage.opening?(dir)
    #endif
    let receipt = dir.appendingPathComponent("info.plist", isDirectory: false)
    var info = stat()
    guard UUID(uuidString: dir.lastPathComponent) != nil,
      lstat(dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
      let proof = try? CopyStamp(at: receipt.path),
      let meta = try? DiskState.read(
        [String: String].self, from: receipt, maximumBytes: 64 << 10,
        allowLegacy: { $0["attributes"] == nil }),
      let path = meta["path"], !path.isEmpty, let stamp = meta["date"],
      let value = meta["digest"], let digest = Data(base64Encoded: value), digest.count == 32,
      let time = dates.date(from: stamp), (try? CopyStamp(at: receipt.path)) == proof
    else { return nil }
    let attributes = meta["attributes"].flatMap { Data(base64Encoded: $0) }
    guard meta["attributes"] == nil || attributes?.count == 32 else { return nil }
    var result: RecoveryCopy?
    for name in ["local", "server"] {
      let url = dir.appendingPathComponent(name, isDirectory: false)
      var s = stat()
      if lstat(url.path, &s) != 0 {
        guard errno == ENOENT else { return nil }
        continue
      }
      guard result == nil, s.st_mode & S_IFMT == S_IFREG, s.st_size >= 0 else { return nil }
      result = RecoveryCopy(
        id: dir, url: url, path: path, local: name == "local", bytes: s.st_size, time: time,
        owner: identity, folder: CopyNode(info), file: CopyNode(s), receipt: proof,
        digest: digest, attributes: attributes)
    }
    return result
  }

  /// The smoke and reconciliation labs also verify complete histories.
  /// The menu uses recoveryPage and never takes this all-record path.
  package func recoveryCopies() async throws -> [RecoveryCopy] {
    try await RecoveryIO.readCopy(on: recoveryCatalogWorker) {
      let directory = self.recoveryFolder
      guard let initial = try Journal.checkedDirectory(at: directory.path) else { return [] }
      var results = [RecoveryCopy]()
      let dates = ISO8601DateFormatter()
      try CheckedDirectory.details(directory, initial: initial) { name, state in
        guard state.st_mode & S_IFMT == S_IFDIR else { return }
        try autoreleasepool {
          let dir = directory.appendingPathComponent(name, isDirectory: true)
          if let item = try self.recoveryEntry(dir, dates: dates) { results.append(item) }
        }
      }
      try Task.checkCancellation()
      return results.sorted { $0.time > $1.time }
    }
  }

  nonisolated private func plainDirectory(_ url: URL) throws -> Bool {
    var s = stat()
    return lstat(url.path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR
  }

  nonisolated private func checkCopy(_ item: RecoveryCopy) throws {
    var s = stat()
    guard item.owner == identity, try plainDirectory(recoveryFolder),
      lstat(item.id.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR,
      CopyNode(s) == item.folder,
      try CopyStamp(at: item.id.appendingPathComponent("info.plist").path) == item.receipt,
      item.id.deletingLastPathComponent().resolvingSymlinksInPath().path
        == recoveryFolder.resolvingSymlinksInPath().path,
      item.url.deletingLastPathComponent().resolvingSymlinksInPath().path
        == item.id.resolvingSymlinksInPath().path,
      lstat(item.url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG,
      CopyNode(s) == item.file, s.st_size == item.bytes
    else { throw changed }
  }

  /// Keep the session alive and prevent removal for the whole interval,
  /// including time queued behind another file from this same disk.
  private func readRecovery<T: Sendable>(
    _ item: RecoveryCopy, _ body: @Sendable () throws -> T
  ) async throws -> T {
    guard !comparing, !preparing, !publishing else { throw changed }
    try Task.checkCancellation()
    recoveryReaders[item.id, default: 0] += 1
    defer {
      if let count = recoveryReaders[item.id] {
        recoveryReaders[item.id] = count > 1 ? count - 1 : nil
      }
    }
    return try await RecoveryIO.readCopy(on: recoveryWorker) {
      try self.checkCopy(item)
      return try body()
    }
  }

  package func exportCopy(_ item: RecoveryCopy, to dest: URL, in folder: LocalCopyFolder? = nil)
    async throws
  {
    try await readRecovery(item) {
      let target = try ExportFile(dest, in: folder)
      let initial = try InspectedFile(item.url, metadata: true)
      guard initial.digest == item.digest,
        item.attributes == nil || item.attributes == initial.attributes
      else { throw self.changed }
      try target.copy(from: item.url, digest: item.digest, metadata: true, inspected: initial) {
        try initial.recheck(item.url)
        try self.checkCopy(item)
      }
      self.storage.fileHistory.record(
        .export, .local, path: item.path, version: item.digest.base64EncodedString())
    }
  }

  nonisolated private func inspectCopy(
    _ item: RecoveryCopy, with url: URL, retained: RetainedCopy? = nil
  ) throws
    -> RecoveryComparison
  {
    let backup = try InspectedFile(item.url, metadata: true)
    guard backup.digest == item.digest, let attrs = backup.attributes else { throw changed }
    if let expected = item.attributes, attrs != expected { throw changed }
    let other = try InspectedFile(url, metadata: true, retained: retained)
    let same = attrs == other.attributes
    try backup.recheck(item.url)
    try other.recheck(url)
    try checkCopy(item)
    return RecoveryComparison(backup: backup, other: other, sameAttributes: same)
  }

  package func compareCopy(_ item: RecoveryCopy, with url: URL) async throws -> RecoveryComparison {
    try await readRecovery(item) { try self.inspectCopy(item, with: url) }
  }

  func requireIndependentCopy(
    _ item: RecoveryCopy, keeping url: URL, retained: RetainedCopy? = nil
  ) async throws
    -> RecoveryComparison
  {
    try await readRecovery(item) {
      let result = try self.inspectCopy(item, with: url, retained: retained)
      var relationship: FileManager.URLRelationship = .other
      try FileManager.default.getRelationship(
        &relationship, ofDirectoryAt: self.directory.resolvingSymlinksInPath(),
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
  }

  private func requireRemovable(_ item: RecoveryCopy) throws {
    guard recoveryReaders[item.id] == nil else {
      throw Failure(L("Aguarde a operação atual terminar."), 423)
    }
    guard !comparing, !publishing, !preparing else { throw changed }
    try checkCopy(item)
  }

  package func trashCopy(_ item: RecoveryCopy, keeping selected: RetainedCopy) async throws {
    try await moveRecovery(item, keeping: selected) {
      try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }
  }

  func moveRecovery(
    _ item: RecoveryCopy, keeping selected: RetainedCopy, using move: @Sendable (URL) throws -> Void
  ) async throws {
    try requireRemovable(item)
    try selected.validate()
    let url = selected.url
    let result = try await requireIndependentCopy(item, keeping: url, retained: selected)
    // A new reader or publication can start while the bytes are checked.
    // Finish on the actor, without suspension between rechecking and trash.
    try requireRemovable(item)
    let fm = FileManager.default
    let names = try fm.contentsOfDirectory(atPath: item.id.path)
    guard Set(names).subtracting(["info.plist", item.url.lastPathComponent, ".DS_Store"]).isEmpty
    else { throw changed }
    try Task.checkCancellation()
    try result.backup.recheck(item.url)
    try result.other.recheck(url)
    try selected.validate()
    try Task.checkCancellation()
    try move(item.id)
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
