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
  package var largest: Int64 { manifest.files.lazy.map(\.entry.size).max() ?? 0 }

  static func location(_ storage: Storage, _ path: String, base: URL?) -> URL {
    let key = storage.profile.recoveryTarget(path).replacingOccurrences(of: "/", with: "_")
    let root =
      base ?? EditSession.root.deletingLastPathComponent().appendingPathComponent("Transfers")
    return root.appendingPathComponent(key)
  }

  /// Preserve the exact existing prefix. A new component uses the same
  /// spelling that Storage.canonical chooses for a previously absent key.
  private static func key(_ target: String, _ relative: String) -> String {
    relative.isEmpty
      ? target : target.appendingRemote(relative.precomposedStringWithCanonicalMapping)
  }

  private static func lookup(_ storage: Storage, _ path: String) async throws -> Entry? {
    let (resolved, entry) = try await storage.resolvedItem(path)
    guard resolved.utf8.elementsEqual(path.utf8) else { throw FolderCopy.conflict(path) }
    return entry
  }

  private static func snapshot(
    _ origin: Storage, _ path: String, folder: Bool, workspace: URL, control: DownloadControl
  ) async throws -> FolderSnapshot {
    if folder {
      return try await FolderSnapshot.capture(
        origin, source: path, destination: workspace, control: control)
    }
    let (path, entry) = try await origin.resolvedFile(path, fresh: true)
    guard entry.size >= 0 else { throw FolderCopy.conflict(path) }
    var value = FolderSnapshot()
    value.source = path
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
    let (target, existing) = try await destination.resolvedItem(target, fresh: true)
    guard try await lookup(destination, parent(target))?.directory == true else {
      throw FolderCopy.conflict(target)
    }
    if let existing, !resume || existing.directory != folder {
      throw Failure(L("Destino indisponível."), 412)
    }
    let plan = try await snapshot(
      source, path, folder: folder, workspace: workspace, control: DownloadControl())
    if folder {
      for dir in plan.directories {
        let key = Self.key(target, dir)
        guard try destination.profile.path(key).utf8.count < 1024 else {
          throw Failure(L("Caminho muito longo."))
        }
      }
    }
    for file in plan.files {
      let key = Self.key(target, file.relative)
      guard try destination.profile.path(key).utf8.count <= 1024 else {
        throw Failure(L("Caminho muito longo."))
      }
    }
    try source.checkReadSession(a)
    try destination.checkSession(b)
    return Self(
      origin: source, destination: destination, path: plan.source, target: target, sourceSession: a,
      destinationSession: b, folder: folder, manifest: plan, workspace: workspace, resuming: resume)
  }

  private func check() throws {
    try Task.checkCancellation()
    try origin.checkReadSession(sourceSession)
    try destination.checkSession(destinationSession)
  }

  /// Fixed-size evidence for an object that was acknowledged before an
  /// interruption. The ETag alone may repeat when someone uploads equal bytes.
  private static func proof(_ path: String, object: Entry, digest: Data) -> Data {
    let values = [
      path, object.name, object.etag, String(object.size),
      String(object.modified.timeIntervalSinceReferenceDate.bitPattern),
    ]
    return Data(SHA256.hash(data: digest + Data(values.joined(separator: "\0").utf8)))
  }

  @discardableResult
  private func confirm(_ storage: Storage, _ path: String, _ expected: Entry, _ digest: Data?)
    async throws -> Data
  {
    try await storage.checkCopySource(path, entry: expected)
    try check()
    let actual = try await Data(storage.verifyUpload(path, entry: expected))
    guard digest == nil || digest == actual else { throw FolderCopy.conflict(path) }
    try await storage.checkCopySource(path, entry: expected)
    try check()
    return actual
  }

  private var emptyLeaves: [String] {
    guard folder else { return [] }
    var parents = Set(manifest.files.map { parent($0.relative) })
    for dir in manifest.directories.dropFirst() { parents.insert(parent(dir)) }
    return manifest.directories.filter { !parents.contains($0) }
  }

  private func marker(_ dst: String) async throws -> Data {
    guard try await Self.lookup(destination, dst)?.directory == true else {
      throw FolderCopy.conflict(dst)
    }
    return try await destination.markerProof(dst, session: destinationSession)
  }

  private func deliverMarker(
    _ dst: String, in batch: FolderCopy, index: Int, review: () async throws -> Void
  ) async throws {
    let position = count + 2 * index
    let intent = Data(SHA256.hash(data: Data(("Mountly create marker\0" + dst).utf8)))
    destination.refresh()
    if let started = try batch.proof(position) {
      // A missing marker after an interruption can also be a deletion
      // by another client. Never issue a second PUT on that path.
      guard started == intent else { throw FolderCopy.conflict(dst) }
    } else {
      guard try await Self.lookup(destination, dst) == nil else { throw FolderCopy.conflict(dst) }
      try await review()
      try batch.record(position, intent)
      try batch.flush(durable: true)
      try check()
      try await destination.apply(
        .mkdir, to: dst, session: destinationSession, reviewedParent: parent(target))
    }
    let stamp = try await marker(dst)
    try check()
    if let prior = try batch.proof(position + 1) {
      guard prior == stamp else { throw FolderCopy.conflict(dst) }
    } else {
      try batch.record(position + 1, stamp)
      try batch.flush(durable: true)
    }
  }

  @concurrent package func run(
    control: DownloadControl,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    func confirmPlan() async throws {
      try check()
      let current = try await Self.snapshot(
        origin, path, folder: folder, workspace: workspace, control: control)
      guard current.identity == manifest.identity else { throw FolderCopy.conflict(path) }
      try check()
    }
    try await control.checkpoint()
    var reviewedAt = control.pauseSequence
    try await confirmPlan()
    let base = workspace.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    destination.refresh()
    guard try await Self.lookup(destination, parent(target))?.directory == true,
      (try FolderCopy.info(FolderCopy.staging(workspace)) != nil) == resuming
    else { throw FolderCopy.conflict(target) }
    if !resuming, try await Self.lookup(destination, target) != nil {
      throw FolderCopy.conflict(target)
    }
    let leaves = emptyLeaves
    let format = leaves.isEmpty ? "Mountly delivery 3\0" : "Mountly delivery 4\0"
    var ledger = manifest
    // The workspace name comes from the requested path. Bind the actual
    // resolved destination too, so a restart cannot adopt a renamed prefix.
    ledger.identity = Data(
      SHA256.hash(
        data:
          Data(format.utf8) + manifest.identity + Data(target.utf8)))
    ledger.directories = [""]
    let batch = try FolderCopy(workspace, plan: ledger, emptyFolders: leaves.count)
    var pending = try DeliveryReceipt.read(in: batch, count: count)
    var confirmed = [Entry]()
    var done: Int64 = 0
    await progress(0, bytes)
    for (index, file) in manifest.files.enumerated() {
      reviewedAt = try await control.resumeReview(since: reviewedAt, validate: confirmPlan)
      try check()
      let src = folder ? path.appendingRemote(file.relative) : path
      let dst = Self.key(target, file.relative)
      let anchor = try batch.target(String(index))
      let temp = anchor.url
      let recorded = try batch.proof(index)
      try DeliveryReceipt.validate(pending, in: batch)
      var local = try anchor.current()
      let receipt = pending?.index == index ? pending : nil
      if let local {
        guard receipt?.matches(local) == true, local.modified.bytes == file.entry.size
        else { throw FolderCopy.conflict(src) }
      }
      let digest: Data
      if recorded != nil {
        digest = try await confirm(origin, src, file.entry, receipt?.digest)
      } else if let receipt {
        guard local != nil else { throw FolderCopy.conflict(src) }
        digest = receipt.digest
      } else {
        guard pending == nil, local == nil else { throw FolderCopy.conflict(dst) }
        let offset = done
        let download = try await origin.stageDelivery(
          src, target: anchor, entry: file.entry, control: control,
          workspace: batch.root.appendingPathComponent("stage-" + String(index))
        ) { value, size in
          if value > 0 && value < size { await progress(offset + value / 2, bytes) }
        }
        digest = download.digest
        local = download.stamp
        pending = try DeliveryReceipt.start(
          index, digest: digest, payload: download.stamp, target: anchor, in: batch)
      }
      if recorded == nil && (receipt != nil || !file.entry.versioned) {
        try await confirm(origin, src, file.entry, digest)
      }
      func confirmItem() async throws {
        try await confirmPlan()
        if !file.entry.versioned { try await confirm(origin, src, file.entry, digest) }
      }
      reviewedAt = try await control.resumeReview(since: reviewedAt, validate: confirmItem)
      try check()
      try DeliveryReceipt.validate(pending, in: batch)
      guard try anchor.current() == local else { throw FolderCopy.conflict(src) }
      destination.refresh()
      if let remote = try await Self.lookup(destination, dst) {
        guard recorded != nil || receipt != nil, !remote.directory, remote.versioned,
          remote.size == file.entry.size
        else { throw FolderCopy.conflict(dst) }
        if let recorded, recorded != Self.proof(dst, object: remote, digest: digest) {
          throw FolderCopy.conflict(dst)
        }
        try await confirm(destination, dst, remote, digest)
        if let selected = destination.profile.s3Class,
          try await destination.storageClass(dst, entry: remote) != selected.rawValue
        {
          throw S3StorageClass.mismatch
        }
        confirmed.append(remote)
      } else {
        reviewedAt = try await control.resumeReview(since: reviewedAt, validate: confirmItem)
        try DeliveryReceipt.validate(pending, in: batch)
        guard recorded == nil, pending?.index == index, let local, try anchor.current() == local
        else { throw FolderCopy.conflict(dst) }
        try check()
        guard
          let published = try await destination.apply(
            .put(temp, nil), to: dst, expected: digest, session: destinationSession,
            reviewedParent: parent(target)),
          published.versioned, published.size == file.entry.size
        else { throw FolderCopy.conflict(dst) }
        confirmed.append(published)
      }
      try check()
      try DeliveryReceipt.validate(pending, in: batch)
      guard try anchor.current() == local else { throw FolderCopy.conflict(src) }
      if recorded == nil {
        try batch.record(index, Self.proof(dst, object: confirmed[index], digest: digest))
        try batch.flush(durable: true)
      }
      if let active = pending, active.index == index {
        if let local {
          guard active.matches(local),
            try fileDigest(temp, accepting: { try CopyStamp($0) == local }) == digest
          else { throw FolderCopy.conflict(src) }
          try DeliveryReceipt.validate(active, in: batch)
          try anchor.remove(local)
        }
        try active.retire(in: batch)
        pending = nil
      }
      done += file.entry.size
      await progress(done, bytes)
    }
    for (index, dir) in leaves.enumerated() {
      reviewedAt = try await control.resumeReview(since: reviewedAt, validate: confirmPlan)
      try check()
      try await deliverMarker(Self.key(target, dir), in: batch, index: index) {
        reviewedAt = try await control.resumeReview(since: reviewedAt, validate: confirmPlan)
        try check()
      }
    }
    #if DEBUG
      control.folderVerificationForTesting()
    #endif
    // A pause may outlive both listings. Recheck even the first object
    // before declaring success when it happens during this final pass.
    while true {
      try await control.checkpoint()
      let sequence = control.pauseSequence
      try await confirmPlan()
      destination.refresh()
      for (index, file) in manifest.files.enumerated() {
        try await control.checkpoint()
        try check()
        let dst = Self.key(target, file.relative)
        guard let object = try await Self.lookup(destination, dst),
          object.matchesExactly(confirmed[index])
        else {
          throw FolderCopy.conflict(dst)
        }
      }
      for (index, dir) in leaves.enumerated() {
        try await control.checkpoint()
        try check()
        let dst = Self.key(target, dir)
        guard try await marker(dst) == batch.proof(count + 2 * index + 1) else {
          throw FolderCopy.conflict(dst)
        }
      }
      if try control.ready(since: sequence) { break }
    }
    try check()
    try batch.retire()
  }
}
