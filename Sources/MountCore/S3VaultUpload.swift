import Foundation
import Synchronization

extension Profile {
  package var acceptsS3Vault: Bool { kind == .s3 && canWrite && !usesLocalDisk }
}

extension LocalVault.Contents {
  /// Preparation has no network effects. Retain only the approved encrypted
  /// inventory, never rclone, a password, or a plaintext filename.
  package func reviewS3Vault(
    for storage: Storage, expecting expected: VaultReference? = nil
  ) async throws -> S3VaultUpload {
    let session = storage.currentSession
    guard storage.profile.acceptsS3Vault else { throw Failure(L("Operação indisponível.")) }
    let result = try await RecoveryIO.perform(for: LocalVault.work) {
      let source = try ciphertext()
      guard expected == nil || source.reference == expected else { throw VaultReference.mismatch }
      let verified = try checkContents(reference: source.reference)
      let receipt: String
      switch self {
      case .collection(let tree):
        guard let path = tree.index.paths[VaultCatalog.marker] else { throw LocalVault.invalid }
        receipt = path
      case .file(let file):
        let listing = try file.vault.encryptedListing(file.directory.handle, limit: 4096)
        let rows = try JSONDecoder().decode([VaultIndex.Row].self, from: listing)
        guard rows.count == 2, rows.allSatisfy({ !$0.isDir }),
          Set(rows.map(\.encryptedPath)) == Set(source.digests.keys),
          let marker = rows.first(where: { $0.path == VaultReceipt.filename }),
          marker.size == file.receipt.bytes.count,
          rows.contains(where: { $0.path.utf8.elementsEqual(file.name.utf8) })
        else { throw LocalVault.invalid }
        receipt = marker.encryptedPath
      }
      try source.check()
      return try S3VaultUpload(
        source: source, verified: verified, receipt: receipt,
        profile: storage.profile, session: session)
    }
    try storage.checkSession(session)
    return result
  }
}

/// One approval, one fresh prefix. Local records outlive a lost receipt,
/// but they confer neither replay nor cleanup authority.
package final class S3VaultUpload: Sendable {
  private let source: VaultCiphertext
  private let directory: URL
  private let objects: [S3BatchRecord.Item]
  private let attempted = Mutex(false)
  package let verified: LocalVault.Check
  package let session: Storage.Session
  package let profileID: UUID
  package let prefix: String
  package let bytes: Int64
  package var count: Int { objects.count }
  package var local: URL { source.url }

  fileprivate init(
    source: VaultCiphertext, verified: LocalVault.Check, receipt: String,
    profile: Profile, session: Storage.Session
  ) throws {
    guard source.digests[receipt] != nil, receipt.remoteParent.isEmpty else {
      throw LocalVault.invalid
    }
    let prefix = "Mountly-" + UUID().uuidString.lowercased()
    let entries = source.inventory.rows
    let parents = Set(entries.keys.map(\.remoteParent))
    // The encrypted receipt is the final key. Empty directories need
    // their own marker. Nonempty prefixes already exist via descendants.
    var paths = source.digests.keys.filter { $0 != receipt }.sorted()
    paths += entries.keys.filter { source.digests[$0] == nil && !parents.contains($0) }.sorted()
    paths.append(receipt)
    var bytes: Int64 = 0
    var objects = [S3BatchRecord.Item]()
    for path in paths {
      try Task.checkCancellation()
      guard let row = entries[path] else { throw LocalVault.invalid }
      let size = row.version.bytes ?? 0
      let key = prefix.appendingRemote(path)
      let digest = source.digests[path]
      guard (digest == nil) == (row.version.bytes == nil), size <= Int64.max - bytes
      else { throw LocalVault.invalid }
      guard try profile.path(key).utf8.count + (digest == nil ? 1 : 0) <= 1024 else {
        throw Failure(L("Caminho muito longo."), 400)
      }
      bytes += size
      objects.append(.init(key: key, bytes: size, digest: digest))
    }
    guard objects.count >= 2, objects.count <= S3BatchRecord.maximum else {
      throw LocalVault.invalid
    }
    // Preserve the visible selection as well as the physical ancestor
    // chain for UploadSnapshot's O_NOFOLLOW_ANY.
    try source.folder.validate()
    guard let directory = LocalCopyFolder.physicalDirectory(source.url),
      try FolderCopy.info(directory).map(CopyNode.init) == source.folder.node
    else {
      throw LocalVault.invalid
    }
    self.directory = directory
    self.source = source
    self.objects = objects
    self.verified = verified
    self.session = session
    profileID = profile.id
    self.prefix = prefix
    self.bytes = bytes
  }

  private func original(_ object: S3BatchRecord.Item) throws -> (URL, Entry) {
    try source.folder.validate()
    let path = String(object.key.dropFirst(prefix.count + 1))
    guard let row = source.inventory.rows[path] else { throw LocalVault.invalid }
    let file = try source.inventory.open(path, from: source.folder.handle)
    var info = stat()
    guard fstat(file.fileDescriptor, &info) == 0,
      try VaultInventory.Version(info, device: source.folder.node.device) == row.version
    else { throw LocalVault.invalid }
    let target = directory.appendingPathComponent(path, isDirectory: object.marker)
    return (target, ComparisonFolder.localEntry(row.name, info))
  }
}

extension S3VaultUpload {
  package func requireDestination(_ storage: Storage) throws {
    guard storage.profile.id == profileID, storage.profile.acceptsS3Vault else {
      throw S3BatchRecord.mismatched
    }
    try storage.checkSession(session)
  }

  private func check(
    _ completed: [String: S3BatchObservation], on storage: Storage, control: DownloadControl
  ) async throws {
    try requireDestination(storage)
    try await RecoveryIO.perform(for: LocalVault.work) { try self.source.check() }
    try await control.checkpoint()
    if completed.isEmpty {
      try await storage.validateS3Base("", session: session.generation)
      let (name, entry) = try await storage.resolvedItem(
        prefix, fresh: true, session: session.generation)
      guard name.utf8.elementsEqual(prefix.utf8), entry == nil else {
        throw FolderComparison.changed
      }
    } else {
      let inventory = try await S3VaultListing.read(
        prefix, from: .init(owner: storage, session: session.generation, lane: nil),
        limit: completed.count, control: control
      )
      try inventory.require(completed)
      for (key, item) in completed {
        if case .marker(let stamp) = item {
          try await control.checkpoint()
          guard try await storage.markerProof(key, session: session.generation) == stamp else {
            throw FolderComparison.changed
          }
        }
      }
    }
    try requireDestination(storage)
  }

  @concurrent package func send(
    to storage: Storage, control: DownloadControl, recordingAt base: URL = S3BatchRecord.root,
    observe: (@Sendable (S3ReviewProgress) -> Void)? = nil
  ) async throws {
    try requireDestination(storage)
    guard
      attempted.withLock({ used in
        guard !used else { return false }
        used = true
        return true
      })
    else { throw FolderComparison.changed }
    var completed = [String: S3BatchObservation]()
    var sequence = try await control.review { _ in
      try await check(completed, on: storage, control: control)
    }.sequence
    let writer = try S3BatchWriter(
      profile: storage.profile, prefix: prefix, source: .vault, count: count,
      bytes: bytes, base: base, items: objects, record: { $0 })
    var complete = false
    defer { writer.finish(complete: complete) }
    var existing = Set<String>()
    var done: Int64 = 0
    for (index, object) in objects.enumerated() {
      if index == count - 1 {
        // Missing, replaced or foreign objects prevent receipt publication.
        observe?(.checkingPrefix)
        sequence = try await control.review { _ in
          try await check(completed, on: storage, control: control)
        }.sequence
      }
      sequence = try await control.resumeReview(since: sequence) {
        try await check(completed, on: storage, control: control)
      }
      try requireDestination(storage)
      let (url, entry) = try original(object)
      let step = S3ReviewProgress.Item(
        number: index + 1, count: count, prior: done, name: entry.name)
      if object.marker { observe?(.folder(step)) }
      var parent = object.key.remoteParent
      // Only prefixes established by earlier confirmed objects are shared.
      while !parent.isEmpty && existing.insert(parent).inserted { parent = parent.remoteParent }
      let scope = S3VaultWriteScope(root: prefix, prior: completed, path: object.key)
      completed[object.key] = try await storage.publishS3Addition(
        object.key, file: url, source: entry, digest: object.digest, under: parent,
        session: session.generation, reporter: object.marker ? nil : step.reporter(observe),
        vault: scope)
      try writer.acknowledge(completed.count)
      try requireDestination(storage)
      _ = try original(object)
      done += object.bytes
    }
    guard done == bytes && completed.count == count else { throw FolderComparison.changed }
    observe?(.checkingBatch)
    _ = try await control.review { _ in
      try await check(completed, on: storage, control: control)
      try await RecoveryIO.perform(for: LocalVault.work) { try self.source.check() }
      try requireDestination(storage)
    }
    complete = true
  }
}
