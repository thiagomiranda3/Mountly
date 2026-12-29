import CryptoKit
import Foundation

/// A copy, never a move. A separate workspace is bound to the exact pair
/// of destinations. No server operation is run by a launch or wake event.
package struct S3Delivery: Sendable {
  private let origin: Storage, destination: Storage
  private let path: String, target: String
  private let sourceSession: UInt64, destinationSession: UInt64
  private let folder: Bool
  private let manifest: FolderSnapshot
  private let workspace: URL
  package let resuming: Bool
  package var count: Int { manifest.files.count }
  package var bytes: Int64 { manifest.bytes }
  package var largest: Int64 { manifest.files.map(\.entry.size).max() ?? 0 }

  private struct Publication: Codable {
    let identity: Data
    let index: Int
    let digest: Data
  }

  static func location(_ storage: Storage, _ path: String, base: URL?) -> URL {
    let key = storage.profile.recoveryTarget(path).replacingOccurrences(of: "/", with: "_")
    let root =
      base ?? EditSession.root.deletingLastPathComponent().appendingPathComponent("Transfers")
    return root.appendingPathComponent(key)
  }

  private static func lookup(_ storage: Storage, _ path: String) async throws -> Entry? {
    do { return try await storage.stat(path) } catch let e as Failure where e.status == 404 {
      return nil
    }
  }

  private static func snapshot(
    _ origin: Storage, _ path: String, folder: Bool, workspace: URL, control: DownloadControl
  ) async throws -> FolderSnapshot {
    if folder {
      return try await FolderSnapshot.capture(
        origin, source: path, destination: workspace, control: control)
    }
    origin.refresh()
    let entry = try await origin.stat(path)
    guard !entry.directory, entry.size >= 0 else { throw FolderCopy.conflict(path) }
    var value = FolderSnapshot()
    value.files = [.init(relative: "", entry: entry)]
    value.bytes = entry.size
    let components = [
      "Mountly-single-1", origin.profile.recoveryTarget(path), workspace.path, entry.etag,
      String(entry.size), String(entry.modified.timeIntervalSinceReferenceDate.bitPattern),
    ]
    value.identity = Data(SHA256.hash(data: Data(components.joined(separator: "\0").utf8)))
    return value
  }

  @concurrent package static func review(
    _ source: Storage, path: String, folder: Bool,
    to destination: Storage, target: String, base: URL? = nil
  ) async throws -> Self {
    guard source.profile.kind.usesRename || source.profile.kind == .dav, !source.profile.writableDisk,
      destination.profile.kind == .s3, destination.profile.canWrite,
      !destination.profile.usesLocalDisk,
      !path.isEmpty, !target.isEmpty, try pathParts(path).joined(separator: "/") == path,
      try pathParts(target).joined(separator: "/") == target
    else {
      throw Failure(L("Operação indisponível."))
    }
    let a = source.sessionGeneration
    let b = destination.sessionGeneration
    let workspace = location(destination, target, base: base)
    let resume = try FolderCopy.info(FolderCopy.staging(workspace)) != nil
    destination.refresh()
    guard try await destination.stat(parent(target)).directory else {
      throw FolderCopy.conflict(target)
    }
    if let existing = try await lookup(destination, target), !resume || existing.directory != folder
    {
      throw Failure(L("Destino indisponível."), 412)
    }
    let plan = try await snapshot(
      source, path, folder: folder, workspace: workspace, control: DownloadControl())
    if folder {
      for dir in plan.directories {
        let key = dir.isEmpty ? target : target.appendingRemote(dir)
        guard try destination.profile.path(key).utf8.count < 1024 else {
          throw Failure(L("Caminho muito longo."))
        }
      }
    }
    for file in plan.files {
      let key = folder ? target.appendingRemote(file.relative) : target
      guard try destination.profile.path(key).utf8.count <= 1024 else {
        throw Failure(L("Caminho muito longo."))
      }
    }
    try source.checkReadSession(a)
    try destination.checkSession(b)
    return Self(
      origin: source, destination: destination, path: path, target: target, sourceSession: a,
      destinationSession: b, folder: folder, manifest: plan, workspace: workspace, resuming: resume)
  }

  private func check() throws {
    try Task.checkCancellation()
    try origin.checkReadSession(sourceSession)
    try destination.checkSession(destinationSession)
  }

  private func confirm(_ storage: Storage, _ path: String, _ expected: Entry, _ digest: Data)
    async throws
  {
    storage.refresh()
    guard try await storage.stat(path) == expected,
      try await Data(storage.verifyUpload(path, entry: expected)) == digest
    else { throw FolderCopy.conflict(path) }
    storage.refresh()
    guard try await storage.stat(path) == expected else { throw FolderCopy.conflict(path) }
    try check()
  }

  @concurrent package func run(
    control: DownloadControl,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    try await control.checkpoint()
    try check()
    let current = try await Self.snapshot(
      origin, path, folder: folder, workspace: workspace, control: control)
    guard current.identity == manifest.identity else { throw FolderCopy.conflict(path) }
    let base = workspace.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    destination.refresh()
    guard try await destination.stat(parent(target)).directory,
      (try FolderCopy.info(FolderCopy.staging(workspace)) != nil) == resuming
    else { throw FolderCopy.conflict(target) }
    if !resuming, try await Self.lookup(destination, target) != nil {
      throw FolderCopy.conflict(target)
    }
    var ledger = manifest
    ledger.directories = [""]
    let batch = try FolderCopy(workspace, plan: ledger)
    let marker = batch.root.appendingPathComponent("publication.plist")
    var pending: Publication?
    if try FolderCopy.info(marker) != nil {
      let decoded = try DiskState.read(Publication.self, from: marker, allowLegacy: { _ in false })
      guard decoded.identity == manifest.identity, manifest.files.indices.contains(decoded.index),
        decoded.digest.count == 32
      else { throw FolderCopy.conflict(target) }
      pending = decoded
    }
    var confirmed = [Entry]()
    var done: Int64 = 0
    await progress(0, bytes)
    for (index, file) in manifest.files.enumerated() {
      try await control.checkpoint()
      try check()
      let src = folder ? path.appendingRemote(file.relative) : path
      let dst = folder ? target.appendingRemote(file.relative) : target
      let temp = batch.tree.appendingPathComponent(String(index))
      let recorded = try batch.proof(index)
      let receipt = pending?.index == index ? pending : nil
      let local = try FolderCopy.info(temp)
      if let local {
        guard local.st_mode & S_IFMT == S_IFREG, local.st_nlink == 1,
          local.st_size == file.entry.size
        else { throw FolderCopy.conflict(src) }
      }
      let digest: Data
      if let recorded {
        digest = recorded
      } else if let receipt {
        digest = receipt.digest
      } else if local != nil {
        digest = try fileDigest(temp)
      } else {
        guard pending == nil else { throw FolderCopy.conflict(dst) }
        let offset = done
        guard
          let hash = try await origin.download(
            src, to: temp, control: control, batchEntry: file.entry, verifiedCopy: true,
            captureOriginalHash: true,
            workspace: batch.root.appendingPathComponent("stage-" + String(index)),
            progress: { value, size in
              if value > 0 && value < size { await progress(offset + value / 2, bytes) }
            })
        else { throw FolderCopy.conflict(src) }
        digest = hash
      }
      if recorded != nil || receipt != nil || local != nil || !file.entry.versioned {
        try await confirm(origin, src, file.entry, digest)
      }
      try await control.checkpoint()
      try check()
      destination.refresh()
      if let remote = try await Self.lookup(destination, dst) {
        guard recorded != nil || receipt != nil, !remote.directory, remote.versioned,
          remote.size == file.entry.size
        else { throw FolderCopy.conflict(dst) }
        try await confirm(destination, dst, remote, digest)
        if let selected = destination.profile.s3Class,
          try await destination.storageClass(dst, entry: remote) != selected.rawValue
        {
          throw S3StorageClass.mismatch
        }
        confirmed.append(remote)
      } else {
        guard recorded == nil, try fileDigest(temp) == digest else {
          throw FolderCopy.conflict(dst)
        }
        try DiskState.write(
          Publication(identity: manifest.identity, index: index, digest: digest), to: marker)
        try check()
        guard
          let published = try await destination.apply(
            .put(temp, nil), to: dst, expected: digest, session: destinationSession),
          published.versioned, published.size == file.entry.size
        else { throw FolderCopy.conflict(dst) }
        confirmed.append(published)
      }
      try check()
      if recorded == nil { try batch.record(index, digest) }
      try batch.flush()
      if pending == nil || receipt != nil {
        if unlink(marker.path) != 0 && errno != ENOENT { throw FolderCopy.conflict(dst) }
        pending = nil
      }
      if try FolderCopy.info(temp) != nil {
        guard try fileDigest(temp) == digest, unlink(temp.path) == 0 else {
          throw FolderCopy.conflict(src)
        }
      }
      done += file.entry.size
      await progress(done, bytes)
    }
    if folder {
      // Only empty leaves need explicit S3 directory markers.
      var parents = Set(manifest.files.map { parent($0.relative) })
      for dir in manifest.directories.dropFirst() { parents.insert(parent(dir)) }
      for dir in manifest.directories where !parents.contains(dir) {
        try await control.checkpoint()
        try check()
        let dst = dir.isEmpty ? target : target.appendingRemote(dir)
        destination.refresh()
        if let existing = try await Self.lookup(destination, dst) {
          guard existing.directory else { throw FolderCopy.conflict(dst) }
        } else {
          try await destination.apply(.mkdir, to: dst, session: destinationSession)
          guard try await destination.stat(dst).directory else { throw FolderCopy.conflict(dst) }
        }
      }
    }
    let final = try await Self.snapshot(
      origin, path, folder: folder, workspace: workspace, control: control)
    guard final.identity == manifest.identity else { throw FolderCopy.conflict(path) }
    // A previously verified object could have changed while subsequent
    // files were in flight. Re-list the destination before declaring success.
    destination.refresh()
    for (index, file) in manifest.files.enumerated() {
      try await control.checkpoint()
      try check()
      let dst = folder ? target.appendingRemote(file.relative) : target
      let object = try await destination.stat(dst)
      guard object == confirmed[index], object.etag.utf8.elementsEqual(confirmed[index].etag.utf8)
      else {
        throw FolderCopy.conflict(dst)
      }
    }
    try check()
    try batch.retire()
  }
}
