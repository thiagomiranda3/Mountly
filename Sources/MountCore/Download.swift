import CryptoKit
import Foundation

/// One control per explicit download. Parking the continuation releases the
/// volume queue, so a paused copy does not stall Finder or the idle timer.
package final class DownloadControl: @unchecked Sendable {
  private let lock = NSLock()
  private var paused = false, cancelled = false
  private var waiter: CheckedContinuation<Void, Never>?
  package init() {}
  var suspended: Bool { lock.withLock { paused || cancelled } }
  fileprivate func checkCancelled() throws {
    try Task.checkCancellation()
    if lock.withLock({ cancelled }) { throw CancellationError() }
  }
  fileprivate func checkReading() throws {
    try Task.checkCancellation()
    try lock.withLock {
      if cancelled { throw CancellationError() }
      if paused { throw Paused() }
    }
  }
  package func pause() { lock.withLock { paused = true } }
  package func resume() { wake(cancel: false) }
  package func cancel() { wake(cancel: true) }
  private func wake(cancel: Bool) {
    let blocked = lock.withLock {
      cancelled = cancelled || cancel
      paused = false
      defer { waiter = nil }
      return waiter
    }
    blocked?.resume()
  }
  func checkpoint() async throws {
    try Task.checkCancellation()
    if lock.withLock({ paused && !cancelled }) {
      await withTaskCancellationHandler {
        await withCheckedContinuation { c in
          let ready = lock.withLock {
            if !paused || cancelled { return true }
            waiter = c
            return false
          }
          if ready { c.resume() }
        }
      } onCancel: {
        self.cancel()
      }
    }
    try checkCancelled()
  }
}

private struct Paused: Error {}

extension Storage {
  @concurrent package func download(
    _ path: String, to dest: URL, control: DownloadControl, verifiedCopy: Bool = false,
    version: S3Revision? = nil,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let verify = verifiedCopy || version != nil
    do {
      let digest = try await download(
        path, to: dest, control: control, batchEntry: nil,
        verifiedCopy: verify, captureOriginalHash: verify && fileHistory.enabled,
        version: version, progress: progress)
      if verify {
        fileHistory.record(.download, .local, path: path, version: digest?.base64EncodedString())
      }
    } catch {
      if verify {
        fileHistory.record(
          .download, error is CancellationError ? .cancelled : .needsReview, path: path)
      }
      throw error
    }
  }
  // A batch writes to private staging. Its caller checks a fresh listing
  // before and after the whole group, before exposing any staged file.
  @discardableResult @concurrent func download(
    _ path: String, to dest: URL, control: DownloadControl, batchEntry: Entry?,
    verifiedCopy: Bool = false, captureOriginalHash: Bool = false, version: S3Revision? = nil,
    workspace: URL? = nil, shared: PairedSource? = nil, required: DownloadProof? = nil,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws -> Data? {
    var joined = false
    let fm = FileManager.default
    let dir = (workspace ?? dest).deletingLastPathComponent()
    guard dest.isFileURL, !fm.fileExists(atPath: dest.path) else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    try await control.checkpoint()
    let token = sessionGeneration
    if let required {
      guard verifiedCopy, batchEntry == nil, shared == nil, version == nil, workspace == nil,
        required.path.utf8.elementsEqual(path.utf8), required.digest.count == 32
      else { throw DownloadProof.unavailable }
      try required.validate()
    }
    let entry: Entry
    if let version {
      guard version.path.utf8.elementsEqual(path.utf8), version.downloadable else {
        throw Failure(L("O servidor não confirmou a versão escolhida."))
      }
      entry = version.entry
      _ = try await versionData(version, offset: 0, count: 0)
    } else if let shared {
      // The common preflight just obtained this fresh strong version.
      // Each request is conditional and each destination revalidates at EOF.
      entry = shared.entry
    } else {
      if batchEntry == nil { refresh() }
      entry = try await stat(path)
    }
    if let shared {
      try checkReadSession(shared.session)
      guard shared.entry == entry, shared.path.utf8.elementsEqual(path.utf8),
        shared.owner === self
      else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
    }
    if let batchEntry, entry != batchEntry {
      throw Failure(L("Arquivo modificado durante a cópia."), 412)
    }
    guard !entry.directory else { throw Failure(L("Selecione um arquivo.")) }
    if let required {
      guard let name = path.split(separator: "/").last, entry.name.utf8.elementsEqual(name.utf8),
        entry.size == required.size
      else { throw DownloadProof.unavailable }
    }
    let checkpoint: CopyCheckpoint?
    let file: FileHandle
    let temp: URL
    if required == nil && version == nil && verifiedCopy && profile.kind.web && entry.versioned
      && (workspace == nil || entry.size >= 16 << 20)
    {
      let saved = try await CopyCheckpoint(
        profile: profile, path: filePath(path), entry: entry,
        destination: workspace ?? dest)
      checkpoint = saved
      temp = saved.temp
      file = saved.file
    } else {
      checkpoint = nil
      temp = dir.appendingPathComponent(".Mountly-\(UUID().uuidString).partial")
      let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      guard fd >= 0 else { throw Failure(L("Não foi possível criar a cópia local.")) }
      file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    var pos = checkpoint?.offset ?? 0
    var hash = SHA256()
    var completed = false
    defer {
      if let checkpoint {
        if completed || checkpoint.offset == 0 {
          checkpoint.clean()
        } else {
          try? checkpoint.save()
        }
      } else if !completed {
        unlink(temp.path)
      }
      try? file.close()
    }
    if let free = try dir.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity, entry.size - pos > Int64(free)
    {
      throw Failure(L("Espaço insuficiente no Mac."), 507)
    }
    var last = ContinuousClock.now
    await progress(pos, entry.size)
    var lane: VersionLane?
    var window = VersionWindow()
    while pos < entry.size {
      if control.suspended { lane = nil }
      try await control.checkpoint()
      try checkReadSession(token)
      if let version {
        let offset = pos
        let remaining = entry.size - offset
        // A version GET on the serial volume queue delays every unrelated
        // DiskImages request. Use the existing extra lane alone during
        // interactive reads. Sample a large local restore off that queue too.
        let foreground = diskIsReading
        let first = offset == 0 && remaining >= 2 * VersionWindow.block && profile.usesLocalDisk
        let paired = !foreground && window.allowsPair(
          remaining: remaining, bandwidth: profile.bandwidth,
          memoryOK: ReadMemory.shared.permitsParallelRead)
        let reserved = profile.bandwidth == 0 && (first || foreground || paired) && reserveParallelRead()
        defer { if reserved { releaseParallelRead() } }
        if reserved {
          if lane == nil { lane = try await acquireVersionLane() }
        } else {
          lane = nil
        }
        if control.suspended {
          lane = nil
          continue
        }
        try checkReadSession(token)
        let began = ContinuousClock.now
        let parts: [Data]
        if let lane, paired, !diskIsReading {
          async let first = versionData(version, offset: offset, count: VersionWindow.block)
          async let next = extraRange(
            version, offset: offset + Int64(VersionWindow.block), lane: lane, token: token)
          parts = try await [first, next]
        } else if let lane {
          parts = [
            try await extraRange(
              version, offset: offset, count: min(VersionWindow.block, Int(remaining)),
              lane: lane, token: token)
          ]
        } else {
          parts = [
            try await versionData(
              version, offset: offset, count: min(VersionWindow.block, Int(remaining)))
          ]
        }
        window.observe(began.duration(to: .now), paired: parts.count == 2)
        if control.suspended || (window.backedOff && !diskIsReading) { lane = nil }
        // Finish staging the already verified range before parking. The
        // next checkpoint is outside the lifetime of both buffers and the
        // reservation. Publication still has its own cancellation barrier.
        try control.checkCancelled()
        try checkReadSession(token)
        for bytes in parts {
          try file.write(contentsOf: bytes)
          hash.update(data: bytes)
          pos += Int64(bytes.count)
        }
        if pos == entry.size { lane = nil }
        if last.duration(to: .now) >= .milliseconds(200) || pos == entry.size {
          await progress(pos, entry.size)
          last = .now
        }
        continue
      }
      do {
        let opening: StreamTicket?
        if !joined, pos == 0, let shared, let gate = shared.gate {
          joined = true
          opening = try await gate.claim(shared)
        } else {
          opening = nil
        }
        try await consume(path, entry: entry, range: pos..<entry.size, prepared: opening) { bytes in
          try control.checkReading()
          if let checkpoint {
            try checkpoint.append(bytes)
          } else {
            try file.write(contentsOf: bytes)
            if verifiedCopy || captureOriginalHash { hash.update(data: bytes) }
          }
          pos += Int64(bytes.count)
          if last.duration(to: .now) >= .milliseconds(200) || pos == entry.size {
            await progress(pos, entry.size)
            last = .now
          }
        }
      } catch is Paused {
        // Release the producer and connection for long pauses. Resume only
        // if a fresh listing still matches the original source.
        try await control.checkpoint()
        refresh()
        guard try await stat(path) == entry else {
          throw Failure(L("Arquivo modificado durante a cópia."), 412)
        }
      }
    }
    try await control.checkpoint()
    lane = nil
    // Apply a known server mtime through the open descriptor, before the
    // verified inode/timestamp check. The epoch denotes an unknown date.
    // Destination filesystems may round or decline timestamps.
    if verifiedCopy {
      let seconds = entry.modified.timeIntervalSince1970
      var info = Darwin.stat()
      if seconds.isFinite, seconds > 0, seconds < 253_402_300_800,
        fstat(file.fileDescriptor, &info) == 0
      {
        let whole = seconds.rounded(.down)
        let mtime = timespec(tv_sec: Int(whole), tv_nsec: Int((seconds - whole) * 1e9))
        _ = futimens(file.fileDescriptor, [info.st_atimespec, mtime])
      }
    }
    if let checkpoint { try checkpoint.save() } else { try file.synchronize() }
    let verified: Data?
    var checked = Darwin.stat()
    if verifiedCopy {
      guard fstat(file.fileDescriptor, &checked) == 0 else {
        throw Failure(L("Leitura incompleta."))
      }
      let expected = Data((checkpoint?.hash ?? hash).finalize())
      if let required, expected != required.digest { throw DownloadProof.unavailable }
      guard try fileDigest(temp) == expected else {
        throw Failure(
          L("A cópia local diverge dos dados recebidos. O destino foi preservado."), 412)
      }
      verified = expected
    } else {
      verified = nil
    }
    guard pos == entry.size else { throw Failure(L("Leitura incompleta.")) }
    if version == nil {
      if batchEntry == nil { refresh() }
      guard try await stat(path) == entry else {
        throw Failure(L("Arquivo modificado durante a cópia."), 412)
      }
    }
    // A saved digest from before the interruption verifies the entire
    // version independently, including any resumed or unversioned ranges.
    if required == nil && batchEntry == nil && !entry.versioned && profile.kind != .demo {
      // A timestamp and length cannot detect a splice across a pause or
      // a reconnect. Batch downloads are verified by EditSession instead.
      try await control.checkpoint()
      guard try await Data(verifyUpload(path, entry: entry)) == (verified ?? fileDigest(temp))
      else {
        throw Failure(L("Arquivo modificado durante a cópia."), 412)
      }
      refresh()
      guard try await stat(path) == entry else {
        throw Failure(L("Arquivo modificado durante a cópia."), 412)
      }
    }
    try await control.checkpoint()
    try required?.validate()
    try control.checkCancelled()
    try checkReadSession(token)
    if verifiedCopy {
      // Ensure the pathname still refers to the exact staged file and refuse
      // replacement even when the destination appeared during verification.
      var opened = Darwin.stat()
      var current = Darwin.stat()
      guard fstat(file.fileDescriptor, &opened) == 0, lstat(temp.path, &current) == 0,
        current.st_ino == opened.st_ino, current.st_dev == opened.st_dev,
        current.st_nlink == 1, current.st_size == entry.size,
        current.st_mtimespec.tv_sec == checked.st_mtimespec.tv_sec,
        current.st_mtimespec.tv_nsec == checked.st_mtimespec.tv_nsec,
        current.st_ctimespec.tv_sec == checked.st_ctimespec.tv_sec,
        current.st_ctimespec.tv_nsec == checked.st_ctimespec.tv_nsec,
        renamex_np(temp.path, dest.path, UInt32(RENAME_EXCL)) == 0
      else { throw Failure(L("Não foi possível publicar a cópia sem substituir o destino.")) }
    } else {
      try file.close()
      try fm.moveItem(at: temp, to: dest)
    }
    completed = true
    return captureOriginalHash ? (verified ?? Data(hash.finalize())) : nil
  }
}
