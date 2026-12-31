import CryptoKit
import Foundation

/// Only names from a fresh, complete listing are used as paths. An old
/// checkpoint supplies evidence for that listing, never instructions to copy.
struct FolderSnapshot {
  struct File {
    let relative: String
    let entry: Entry
  }
  // This is the exact path returned by the server during the first
  // listing, including ancestors outside the manifest.
  var source = ""
  var files = [File]()
  var directories = [""]
  var bytes: Int64 = 0
  var identity = Data()
  // Local control state only, never part of the persistent copy identity.
  private(set) var reviewedAt: UInt64 = 0

  static func capture(
    _ storage: Storage, source: String, destination: URL,
    control: DownloadControl, selection: [String: Bool]? = nil, session expected: UInt64? = nil,
    during required: UInt64? = nil
  ) async throws -> Self {
    let session = expected ?? storage.sessionGeneration
    // A restricted snapshot must never fall back to the entire parent.
    // Validate the selected types too: a file replaced by a directory could
    // otherwise cause an unexpected recursive download.
    if let selection {
      guard !selection.isEmpty, selection.keys.allSatisfy(validComponent) else {
        throw FolderCopy.conflict(source)
      }
    }
    guard !source.isEmpty || selection != nil,
      try pathParts(source).joined(separator: "/").utf8.elementsEqual(source.utf8)
    else { throw Failure(L("Pasta inexistente."), 404) }
    var confirmedPath: String?
    let captured = try await control.review(during: required) { sequence in
      // Always start with the root. Continuing from the interrupted
      // child could combine two different trees.
      let root = try await storage.resolveForCopy(
        source, fresh: true, session: session, control: control, during: sequence)
      guard root.entry?.directory == true else { throw Failure(L("Pasta inexistente."), 404) }
      if let confirmedPath, !confirmedPath.utf8.elementsEqual(root.path.utf8) {
        throw FolderCopy.conflict(source)
      }
      confirmedPath = root.path
      return try await collect(
        storage, source: root.path, destination: destination, control: control,
        selection: selection, session: session, sequence: sequence)
    }
    try storage.checkReadSession(session)
    return captured.value
  }

  private static func collect(
    _ storage: Storage, source: String, destination: URL, control: DownloadControl,
    selection: [String: Bool]?, session: UInt64, sequence: UInt64
  ) async throws -> Self {
    var plan = Self()
    plan.source = source
    plan.reviewedAt = sequence
    var hash = SHA256()
    func bind(_ value: String) {
      hash.update(data: Data(value.utf8))
      hash.update(data: Data([0]))
    }
    bind(selection == nil ? "Mountly-folder-1" : "Mountly-selection-1")
    bind(storage.profile.recoveryTarget(source))
    bind(destination.standardizedFileURL.path)
    var cursor = 0
    while cursor < plan.directories.count {
      guard try control.ready(since: sequence) else { throw DownloadPaused() }
      let folder = plan.directories[cursor]
      cursor += 1
      let remote = folder.isEmpty ? source : source.appendingRemote(folder)
      let items: [Entry]
      if folder.isEmpty, let selection, storage.profile.usesLargeCatalog {
        // Avoid materializing a million siblings for a small Finder selection.
        // S3 checks individual objects. Other providers revalidate the
        // directory in pages. Descendants still require a fresh manifest.
        guard selection.count <= 200_000 else { throw FolderCopy.conflict(source) }
        var picked = [Entry]()
        for (name, directory) in selection {
          guard try control.ready(since: sequence) else { throw DownloadPaused() }
          let item = try await storage.stat(
            remote.appendingRemote(name), session: session, copyControl: control)
          guard item.name == name, item.directory == directory else {
            throw FolderCopy.conflict(source)
          }
          picked.append(item)
        }
        items = picked
      } else {
        let listed = try await storage.list(remote, session: session, copyControl: control)
        if folder.isEmpty, let selection {
          items = listed.filter { selection[$0.name] == $0.directory }
          guard items.count == selection.count else { throw FolderCopy.conflict(source) }
        } else {
          items = listed
        }
      }
      guard items.count + plan.files.count + plan.directories.count <= 200_001 else {
        throw Failure(L("Escolha uma subpasta ou use o modo de rede."))
      }
      var names = Set<String>()
      let ordered = items.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
      for (index, item) in ordered.enumerated() {
        if index.isMultiple(of: 256), try !control.ready(since: sequence) { throw DownloadPaused() }
        let path = folder.appendingRemote(item.name)
        guard validComponent(item.name), item.size >= 0,
          names.insert(item.name.folding(options: .caseInsensitive, locale: nil)).inserted,
          destination.path.utf8.count + path.utf8.count < 900
        else {
          throw FolderCopy.conflict(path)
        }
        _ = try pathParts(source.appendingRemote(path))
        bind(path)
        bind(item.directory ? "D" : "F")
        if item.directory {
          plan.directories.append(path)
        } else {
          guard item.size <= Int64.max - plan.bytes else {
            throw Failure(L("Espaço insuficiente no Mac."), 507)
          }
          bind(String(item.size))
          bind(item.etag)
          if !item.versioned {
            bind(String(item.modified.timeIntervalSinceReferenceDate.bitPattern))
          }
          plan.bytes += item.size
          plan.files.append(File(relative: path, entry: item))
        }
      }
    }
    plan.identity = Data(hash.finalize())
    return plan
  }
}

extension Storage {
  @concurrent package func downloadFolder(
    _ source: String, to destination: URL, control: DownloadControl,
    selection: [String: Bool]? = nil, approval: CopyApproval? = nil,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let session = sessionGeneration
    try approval?.validate(self, destination)
    guard destination.isFileURL, try FolderCopy.info(destination) == nil else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    let plan = try await FolderSnapshot.capture(
      self, source: source, destination: destination, control: control, selection: selection,
      session: session)
    let source = plan.source
    func confirmPlan(_ sequence: UInt64) async throws {
      try checkReadSession(session)
      let current = try await FolderSnapshot.capture(
        self, source: source, destination: destination, control: control, selection: selection,
        session: session, during: sequence)
      guard current.identity == plan.identity else { throw FolderCopy.conflict(source) }
      try checkReadSession(session)
    }
    try await downloadBatch(
      plan, to: destination, control: control, approval: approval,
      session: session, reviewedAt: plan.reviewedAt, confirmPlan: confirmPlan, progress: progress)
  }

  /// Both folder downloads and explicitly reviewed differences keep the
  /// same workspace, local proofs and exclusive publication barrier.
  func downloadBatch(
    _ plan: FolderSnapshot, to destination: URL, control: DownloadControl,
    approval: CopyApproval?, session: UInt64, reviewedAt initialSequence: UInt64,
    differences: OfflineServerBatch? = nil, confirmPlan: (UInt64) async throws -> Void,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let source = plan.source
    var reviewedAt = initialSequence
    var resumed = Set<Int>()
    // Receipts are consecutive. For WebDAV only the prefix predating
    // this attempt or the most recent pause needs another response.
    // A torn receipt already requires an independent read below.
    var davRecheckEnd = 0
    if let differences {
      try differences.validate(self)
      guard differences.count == plan.files.count, source.isEmpty, approval != nil else {
        throw OfflineServerCopy.changed
      }
    }
    try checkReadSession(session)
    try approval?.validate(self, destination)
    guard approval?.checkpoint == nil else { throw LocalCopyFolder.changed }
    let batch = try FolderCopy(
      destination, plan: plan, selected: approval?.folder, choice: approval?.batch)
    var done: Int64 = 0
    let total = plan.bytes
    await progress(done, total)
    for (index, file) in plan.files.enumerated() {
      if try !control.ready(since: reviewedAt) {
        reviewedAt = try await control.review(confirmPlan).sequence
        davRecheckEnd = index
      }
      try checkReadSession(session)
      let anchor = try batch.target(file.relative)
      let target = anchor.url
      let remotePath = source.appendingRemote(file.relative)
      let version = differences?.files[index]
      let proof = try batch.proof(index)
      if let local = try anchor.current() {
        guard local.modified.bytes == file.entry.size else {
          throw FolderCopy.conflict(file.relative)
        }
        let digest: Data
        while true {
          do {
            digest = try anchor.digest(
              matching: local, using: CopyVerification(control: control, sequence: reviewedAt))
            break
          } catch is DownloadPaused {
            // Renew the complete manifest before reusing a local receipt,
            // even if pause and resume both arrived within one disk read.
            reviewedAt = try await control.review(confirmPlan).sequence
            davRecheckEnd = index
            try checkReadSession(session)
            try approval?.validate(self, destination)
            try batch.validate()
          }
        }
        try checkReadSession(session)
        if let version {
          if let expected = version.reviewedDigest, expected != digest {
            throw FolderCopy.conflict(file.relative)
          }
          resumed.insert(index)
        }
        if let proof {
          guard proof == digest else { throw FolderCopy.conflict(file.relative) }
          davRecheckEnd = index + 1
        } else {
          // The app may have exited between the exclusive rename and receipt.
          guard
            try await copySourceDigest(
              remotePath, entry: file.entry, session: session, control: control,
              serverFile: version
            ) == digest
          else {
            throw FolderCopy.conflict(file.relative)
          }
          try batch.record(index, digest)
        }
      } else {
        guard proof == nil else { throw FolderCopy.conflict(file.relative) }
        let offset = done
        let work = batch.root.appendingPathComponent("transfer-\(index)")
        guard
          let digest = try await download(
            remotePath, to: target, control: control,
            batchEntry: file.entry, verifiedCopy: true, captureOriginalHash: true, workspace: work,
            target: anchor, session: session, batchReview: version,
            progress: { value, size in
              if value > 0 && value < size { await progress(offset + value, total) }
            })
        else { throw FolderCopy.conflict(file.relative) }
        try batch.record(index, digest)
      }
      try anchor.validate()
      done += file.entry.size
      await progress(done, total)
    }
    // Read each file's bytes once. Rechecking only the metadata after
    // the network work bounds the memory used by the final proof.
    verification: while true {
      try await control.checkpoint()
      let sequence = control.pauseSequence
      try checkReadSession(session)
      let reviewed: Data
      do {
        reviewed = try await batch.reviewTree(
          plan: plan, verification: CopyVerification(control: control, sequence: sequence),
          checkpoint: control.checkpoint)
      } catch is DownloadPaused {
        continue verification
      }
      #if DEBUG
        control.folderVerificationForTesting()
      #endif
      // Metadata-only exports need a second independent response, even
      // with an ETag. A reviewed digest already attests to the first one.
      // Re-read staged items from an earlier attempt or across a pause.
      for (index, file) in plan.files.enumerated() {
        if let differences {
          if differences.files[index].compared, !resumed.contains(index),
            sequence == initialSequence
          {
            continue
          }
        } else if profile.kind == .demo {
          continue
        } else if file.entry.versioned {
          // A WebDAV server may reuse a strong-looking ETag. The
          // current listing cannot attest to bytes saved before a
          // pause or process exit. A pause during verification makes
          // every file older than the current sequence.
          if profile.kind != .dav || (sequence == reviewedAt && index >= davRecheckEnd) {
            continue
          }
        }
        // A pause invalidates earlier files too. Restart at the batch
        // boundary before reading any other payload.
        guard try control.ready(since: sequence) else { continue verification }
        do {
          let remote = try await readCopySourceOnce(
            source.appendingRemote(file.relative), entry: file.entry, session: session,
            control: control, serverFile: differences?.files[index])
          guard try batch.proof(index) == remote else {
            if differences != nil { throw OfflineServerCopy.changed(at: file.relative) }
            throw FolderCopy.conflict(file.relative)
          }
        } catch is DownloadPaused {
          continue verification
        }
      }
      do {
        try await confirmPlan(sequence)
      } catch is DownloadPaused {
        continue verification
      }
      guard try control.ready(since: sequence) else { continue verification }
      try checkReadSession(session)
      let published = try await batch.publish(destination, selected: approval?.folder) {
        let final = try await batch.reviewTree(
          plan: plan, verification: nil, checkpoint: control.checkpoint)
        guard reviewed == final else { throw FolderCopy.conflict(source) }
      } ready: {
        try approval?.validate(self, destination)
        try checkReadSession(session)
        return try control.ready(since: sequence)
      }
      if published { return }
      // A pause may have separated the first proof from the last one by
      // hours. Rebuild the local and remote evidence after resumption.
    }
  }

}

extension FolderCopy {
  /// All folder copies use the same publication proof. A remote transfer
  /// can park here. A local export releases its disk slot and reopens it.
  func reviewTree(
    plan: FolderSnapshot, verification: CopyVerification?, checkpoint: () async throws -> Void
  ) async throws -> Data {
    try validate()
    var fingerprint = FolderFingerprint()
    var remaining = plan.files.count + plan.directories.count - 1
    for name in plan.directories {
      try await checkpoint()
      try autoreleasepool {
        let dir = name.isEmpty ? tree : tree.appendingPathComponent(name)
        guard let local = try FolderCopy.info(dir), local.st_mode & S_IFMT == S_IFDIR else {
          throw FolderCopy.conflict(name)
        }
        fingerprint.include(local)
        remaining -= try CheckedDirectory(dir).verified().count
      }
    }
    guard remaining == 0 else { throw FolderCopy.conflict(tree.lastPathComponent) }
    for (index, file) in plan.files.enumerated() {
      try await checkpoint()
      try autoreleasepool {
        let target = tree.appendingPathComponent(file.relative)
        guard let local = try FolderCopy.info(target), local.st_size == file.entry.size else {
          throw FolderCopy.conflict(file.relative)
        }
        let stamp = try CopyStamp(local)
        fingerprint.include(local)
        if let verification {
          let digest = try verification.digest(at: target.path, matching: stamp)
          guard try proof(index) == digest else { throw FolderCopy.conflict(file.relative) }
        }
      }
    }
    return fingerprint.digest()
  }
}

/// In-memory only, in plan order. No path or entry array is retained.
/// Exclude access time because the digest reads can update it.
private struct FolderFingerprint {
  private var hash = SHA256()
  mutating func include(_ s: stat) {
    var fields = (
      Int64(s.st_dev), Int64(bitPattern: s.st_ino), Int64(s.st_mode), s.st_size,
      Int64(s.st_birthtimespec.tv_sec), Int64(s.st_birthtimespec.tv_nsec),
      Int64(s.st_mtimespec.tv_sec), Int64(s.st_mtimespec.tv_nsec),
      Int64(s.st_ctimespec.tv_sec), Int64(s.st_ctimespec.tv_nsec)
    )
    withUnsafeBytes(of: &fields) { hash.update(bufferPointer: $0) }
  }
  func digest() -> Data { Data(hash.finalize()) }
}
