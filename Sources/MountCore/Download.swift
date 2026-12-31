import CryptoKit
import Foundation

/// Verification reads never advance the destination's byte counter.
package enum CopyPhase: Sendable, Equatable {
  case transferring
  case waitingForReader
  case checkingLocal(checked: Int64, saved: Int64)
  case checkingPrefix(checked: Int64, saved: Int64)
  case checkingServer(checked: Int64, size: Int64)
}

/// One control per explicit download. Parking the continuation releases the
/// volume queue, so a paused copy does not stall Finder or the idle timer.
package final class DownloadControl: @unchecked Sendable {
  private let lock = NSLock()
  let readWaiters = ReadWaiters()
  private var paused = false, cancelled = false
  private var sequence: UInt64 = 0
  private var phase: CopyPhase = .transferring
  private var observePhase: (@Sendable (CopyPhase) -> Void)?

  func observePhases(_ observer: @escaping @Sendable (CopyPhase) -> Void) {
    lock.withLock { observePhase = observer }
  }

  // The one copy task for this destination publishes changes in order.
  // Observers run outside the control lock, including on cancellation.
  @discardableResult
  func setPhase(_ value: CopyPhase) -> CopyPhase {
    let (previous, observer) = lock.withLock {
      let previous = phase
      phase = value
      return (previous, observePhase)
    }
    if previous != value { observer?(value) }
    return previous
  }

  // A waiting connection and an active stream must both be interruptible
  // before the next byte. Detach only this reader when the pipe is shared.
  private var pendingReads: [UUID: @Sendable () -> Void] = [:]
  struct Registration: Sendable {
    fileprivate let id: UUID
    fileprivate let sequence: UInt64
  }
  func registerRead(
    _ id: UUID = UUID(), stop: @escaping @Sendable () -> Void
  ) throws -> Registration {
    try lock.withLock {
      if cancelled { throw CancellationError() }
      if paused { throw DownloadPaused() }
      pendingReads[id] = stop
      return Registration(id: id, sequence: sequence)
    }
  }
  func unregisterRead(_ registration: Registration?) {
    guard let registration else { return }
    lock.withLock { pendingReads[registration.id] = nil }
  }
  private var waiters = [CheckedContinuation<Void, Never>]()
  package init() {}
  var suspended: Bool { lock.withLock { paused || cancelled } }
  #if DEBUG || MOUNTLY_BENCH
    typealias CopyProbe = @Sendable (Int64) -> Duration?
    private var testProbe: CopyProbe?
    var copyProbe: CopyProbe? {
      get { lock.withLock { testProbe } }
      set { lock.withLock { testProbe = newValue } }
    }
  #endif
  #if DEBUG
    var parkedCount: Int { lock.withLock { waiters.count } }
    var monitoredReadCount: Int { lock.withLock { pendingReads.count } }
    private var pauseAfterCheck = false
    private var folderVerified: (@Sendable (DownloadControl) -> Void)?
    func observeFolderVerification(_ action: @escaping @Sendable (DownloadControl) -> Void) {
      lock.withLock { folderVerified = action }
    }
    func folderVerificationForTesting() {
      let observer = lock.withLock {
        defer { folderVerified = nil }
        return folderVerified
      }
      observer?(self)
    }
    func suspendAfterVerificationForTesting() { lock.withLock { pauseAfterCheck = true } }
    fileprivate func verifiedSourceForTesting() {
      let requested = lock.withLock {
        defer { pauseAfterCheck = false }
        return pauseAfterCheck
      }
      if requested { pause() }
    }
  #endif
  package func checkCancelled() throws {
    try Task.checkCancellation()
    if lock.withLock({ cancelled }) { throw CancellationError() }
  }
  /// A managed copy can be waiting on a disk queue or a shared GET.
  /// Withdraw only its own task. Join it even if the button press won
  /// the race with registration. Revalidate after a short pause/resume.
  static func interruptibleRead<T: Sendable>(
    _ control: DownloadControl?, _ read: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    guard let control else { return try await read() }
    try control.checkReading()
    let task = Task {
      try control.checkReading()
      return try await read()
    }
    let registration: DownloadControl.Registration
    do {
      registration = try control.registerRead { task.cancel() }
    } catch {
      task.cancel()
      _ = await task.result
      throw error
    }
    defer { control.unregisterRead(registration) }
    let result = await withTaskCancellationHandler {
      await task.result
    } onCancel: {
      task.cancel()
    }
    try control.checkReading(since: registration)
    return try result.get()
  }

  func checkReading(since registration: Registration? = nil) throws {
    try Task.checkCancellation()
    try lock.withLock {
      if cancelled { throw CancellationError() }
      if paused { throw DownloadPaused() }
      if let registration, registration.sequence != sequence { throw DownloadPaused() }
    }
  }
  var pauseSequence: UInt64 { lock.withLock { sequence } }
  func ready(since observed: UInt64) throws -> Bool {
    try Task.checkCancellation()
    return try lock.withLock {
      if cancelled { throw CancellationError() }
      return !paused && sequence == observed
    }
  }
  package func pause() {
    let reads = lock.withLock {
      if !paused { sequence &+= 1 }
      paused = true
      return Array(pendingReads.values)
    }
    for stop in reads { stop() }
  }
  package func resume() { wake(cancel: false) }
  package func cancel() { wake(cancel: true) }
  private func wake(cancel: Bool) {
    let blocked = lock.withLock {
      cancelled = cancelled || cancel
      paused = false
      defer { waiters = [] }
      return waiters
    }
    if cancel {
      readWaiters.wake()
      for stop in lock.withLock({ Array(pendingReads.values) }) { stop() }
    }
    for waiter in blocked { waiter.resume() }
  }
  func checkpoint() async throws {
    _ = try await waitIfPaused()
  }
  /// A stand-alone check can restart just its own reads. A check made as
  /// part of a larger review must instead return to that review's boundary.
  /// Retain the sequence alongside the answer, so a pause just after the
  /// last read never makes an old answer look current.
  func review<T: Sendable>(
    during required: UInt64? = nil, _ read: (UInt64) async throws -> T
  ) async throws -> (value: T, sequence: UInt64) {
    while true {
      if required == nil { try await checkpoint() }
      let observed = required ?? pauseSequence
      do {
        guard try ready(since: observed) else { throw DownloadPaused() }
        let value = try await read(observed)
        guard try ready(since: observed) else { throw DownloadPaused() }
        return (value, observed)
      } catch is DownloadPaused {
        if required != nil { throw DownloadPaused() }
      }
    }
  }

  func resumeReview(since last: UInt64, validate: () async throws -> Void) async throws -> UInt64 {
    if try ready(since: last) { return last }
    return try await review { _ in try await validate() }.sequence
  }

  /// A pause may outlive the reader's listing. Report it so callers
  /// can renew their evidence before the next read or publication.
  fileprivate func waitIfPaused() async throws -> Bool {
    try Task.checkCancellation()
    var waited = false
    while lock.withLock({ paused && !cancelled }) {
      waited = true
      await withTaskCancellationHandler {
        await withCheckedContinuation { c in
          let ready = lock.withLock {
            if !paused || cancelled { return true }
            waiters.append(c)
            return false
          }
          if ready { c.resume() }
        }
      } onCancel: {
        self.cancel()
      }
    }
    try checkCancelled()
    return waited
  }
}

struct DownloadPaused: Error {}

extension Storage {
  static func requireLocalSpace(in dir: URL, bytes: Int64) throws {
    if let free = try dir.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity, bytes > Int64(free)
    {
      throw Failure(L("Espaço insuficiente no Mac."), 507)
    }
  }

  func checkCopySource(_ source: String, entry: Entry, fresh: Bool = true, session: UInt64? = nil)
    async throws
  {
    let current = try await resolvedFile(source, fresh: fresh, session: session)
    try Self.requireSource(current.path, current.entry, matches: source, entry)
  }

  private static func requireSource(
    _ path: String, _ file: Entry, matches source: String, _ entry: Entry
  ) throws {
    guard path.utf8.elementsEqual(source.utf8), file.matchesExactly(entry) else {
      throw Failure(L("Arquivo modificado durante a cópia."), 412)
    }
  }

  @discardableResult
  private func copyFile(
    _ path: String, matching expected: Entry? = nil, fresh: Bool = true, session: UInt64,
    control: DownloadControl, during sequence: UInt64? = nil
  ) async throws -> (path: String, entry: Entry, sequence: UInt64) {
    let current = try await resolveForCopy(
      path, fresh: fresh, session: session, control: control, during: sequence)
    guard let entry = current.entry, !entry.directory else {
      throw Failure(L("Item não encontrado."), 404)
    }
    if let expected { try Self.requireSource(current.path, entry, matches: path, expected) }
    return (current.path, entry, current.sequence)
  }

  @concurrent package func download(
    _ path: String, to dest: URL, control: DownloadControl, verifiedCopy: Bool = false,
    version: S3Revision? = nil, approval: CopyApproval? = nil,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let verify = verifiedCopy || version != nil
    do {
      let digest = try await download(
        path, to: dest, control: control, batchEntry: nil,
        verifiedCopy: verify, captureOriginalHash: verify && fileHistory.enabled,
        version: version, approval: approval, progress: progress)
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
    workspace: URL? = nil, target: BatchTarget? = nil, shared: PairedSource? = nil,
    required: DownloadProof? = nil, approval: CopyApproval? = nil, session: UInt64? = nil,
    batchReview: OfflineServerCopy? = nil,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws -> Data? {
    try await transfer(
      path, to: dest, control: control, batchEntry: batchEntry, verifiedCopy: verifiedCopy,
      captureOriginalHash: captureOriginalHash, version: version, workspace: workspace,
      target: target, shared: shared, required: required, approval: approval, session: session,
      batchReview: batchReview, progress: progress
    ).digest
  }

  /// The incoming file is already inside a private, unpublished directory
  /// on the edit disk. Create that file exclusively and let the coordinated
  /// installer verify and move it. exFAT cannot do an extra exclusive rename.
  @concurrent func stageIncoming(_ path: String, in folder: URL) async throws -> CopyStamp {
    try await transfer(
      path, to: folder.appendingPathComponent("incoming"), control: DownloadControl(),
      batchEntry: nil, incoming: true, progress: { _, _ in }
    ).stamp
  }

  /// A compared tree is never a resumable workspace. Stage each addition
  /// under a private directory descriptor and give the caller the exact
  /// file stamp for its later exclusive rename into the reviewed tree.
  @concurrent func stageAddition(
    _ path: String, entry: Entry, at url: URL, in parent: FileHandle,
    control: DownloadControl, progress: @Sendable (Int64, Int64) async -> Void
  ) async throws -> (digest: Data, stamp: CopyStamp) {
    let result = try await transfer(
      path, to: url, control: control, batchEntry: entry, verifiedCopy: true,
      captureOriginalHash: true, incoming: true, incomingParent: parent, progress: progress)
    guard let digest = result.digest,
      try CopyStamp(at: url.lastPathComponent, in: parent.fileDescriptor) == result.stamp
    else { throw CopyNode.changed }
    return (digest, result.stamp)
  }

  /// Return the identity of the file that actually received these bytes,
  /// even when a different file later occupies the same name.
  @concurrent func stageDelivery(
    _ path: String, target: BatchTarget, entry: Entry, control: DownloadControl,
    workspace: URL, progress: @Sendable (Int64, Int64) async -> Void
  ) async throws -> (digest: Data, stamp: CopyStamp) {
    let result = try await transfer(
      path, to: target.url, control: control, batchEntry: entry, verifiedCopy: true,
      captureOriginalHash: true, workspace: workspace, target: target, progress: progress)
    guard let digest = result.digest, let current = try target.current(),
      current.node == result.stamp.node, current.modified == result.stamp.modified
    else { throw CopyNode.changed }
    return (digest, current)
  }

  private func transfer(
    _ path: String, to dest: URL, control: DownloadControl, batchEntry: Entry?,
    verifiedCopy: Bool = false, captureOriginalHash: Bool = false, version: S3Revision? = nil,
    workspace: URL? = nil, target: BatchTarget? = nil, shared: PairedSource? = nil,
    required: DownloadProof? = nil, approval: CopyApproval? = nil, session: UInt64? = nil,
    batchReview: OfflineServerCopy? = nil,
    incoming: Bool = false, incomingParent: FileHandle? = nil,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws -> (digest: Data?, stamp: CopyStamp) {
    #if DEBUG || MOUNTLY_BENCH
      let probe = control.copyProbe
    #endif
    var joined = false
    let fm = FileManager.default
    let dir = (workspace ?? dest).deletingLastPathComponent()
    guard approval?.batch == nil else { throw LocalCopyFolder.changed }
    try approval?.validate(self, dest)
    guard dest.isFileURL, !fm.fileExists(atPath: dest.path) else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    let resumedBeforeOpening = try await control.waitIfPaused()
    var entrySequence = control.pauseSequence
    try target?.validate()
    let token = session ?? sessionGeneration
    try checkReadSession(token)
    try approval?.validate(self, dest)
    if let required {
      guard verifiedCopy, batchEntry == nil, shared == nil, version == nil, workspace == nil,
        required.path.utf8.elementsEqual(path.utf8), required.digest.count == 32
      else { throw DownloadProof.unavailable }
      try required.validate()
    }
    // A batch review is only valid for an unpublished, pinned target.
    // Its manifest checks the exact path on a fresh connection at both
    // ends of the batch. Never resolve the entry from Finder's older cache.
    if let batchReview {
      try batchReview.validate(self)
      guard target != nil, workspace != nil, !incoming, required == nil, shared == nil,
        version == nil, verifiedCopy, captureOriginalHash, session != nil,
        batchReview.path.utf8.elementsEqual(path.utf8), batchReview.entry == batchEntry
      else { throw OfflineServerCopy.changed }
    }
    let serverFile = required?.reviewed ?? batchReview
    let independent = serverFile != nil
    let entry: Entry
    let source: String
    let history = version.map { VersionRead($0, on: self, generation: token, control: control) }
    if let history {
      let version = history.revision
      source = version.path
      guard version.path.utf8.elementsEqual(path.utf8), version.downloadable else {
        throw Failure(L("O servidor não confirmou a versão escolhida."))
      }
      entry = version.entry
      _ = try await versionData(history, offset: 0, count: 0)
    } else if let serverFile {
      guard serverFile.path.utf8.elementsEqual(path.utf8) else { throw OfflineServerCopy.changed }
      if batchReview == nil {
        guard !incoming, target == nil, approval != nil, session != nil else {
          throw OfflineServerCopy.changed
        }
        try await serverFile.confirm(self, control: control)
      }
      entry = serverFile.entry
      source = serverFile.path
    } else if let shared {
      // The common preflight just obtained this fresh strong version.
      // Each request is conditional and each destination revalidates at EOF.
      source = shared.path
      entry = shared.entry
    } else {
      let opened = try await copyFile(
        path, fresh: batchEntry == nil, session: token, control: control)
      source = opened.path
      entry = opened.entry
      entrySequence = opened.sequence
    }
    if let shared {
      try checkReadSession(shared.session)
      guard shared.entry.matchesExactly(entry), shared.path.utf8.elementsEqual(path.utf8),
        shared.owner === self
      else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
    }
    @discardableResult
    func revalidate(fresh: Bool = true, during sequence: UInt64? = nil) async throws -> UInt64 {
      if let serverFile {
        return try await serverFile.confirm(self, control: control, during: sequence)
      }
      return try await copyFile(
        source, matching: entry, fresh: fresh, session: token, control: control, during: sequence
      ).sequence
    }
    if resumedBeforeOpening && (shared != nil || batchEntry != nil) {
      entrySequence = try await revalidate()
      try checkReadSession(token)
    }
    if let batchEntry, !entry.matchesExactly(batchEntry) || !source.utf8.elementsEqual(path.utf8) {
      throw Failure(L("Arquivo modificado durante a cópia."), 412)
    }
    guard !entry.directory else { throw Failure(L("Selecione um arquivo.")) }
    if let required {
      guard source.utf8.elementsEqual(path.utf8),
        let name = path.remoteName, entry.name.utf8.elementsEqual(name.utf8),
        entry.size == required.size
      else { throw required.mismatch }
    }
    try checkReadSession(token)
    try approval?.validate(self, dest)
    let checkpoint: CopyCheckpoint?
    let stage: CopyStage
    if !incoming && required == nil && batchReview == nil && version == nil && verifiedCopy
      && profile.kind.web
      && entry.versioned
      && (workspace == nil || entry.size >= 16 << 20)
    {
      let saved = try await CopyCheckpoint(
        profile: profile, path: source, entry: entry,
        destination: workspace ?? dest, selected: approval?.folder, choice: approval?.checkpoint,
        control: control, sequence: entrySequence, revalidate: { _ = try await revalidate() },
        checkTarget: {
          try self.checkReadSession(token)
          try target?.validate()
          try approval?.validate(self, dest)
        })
      checkpoint = saved
      stage = saved.stage
    } else {
      if case .resume = approval?.checkpoint {
        throw Failure(
          L(
            "Não foi possível confirmar a versão da cópia parcial. Preserve-a e escolha outro nome."
          ), 412)
      }
      checkpoint = nil
      stage =
        try incoming
        ? CopyStage(exclusive: dest, parent: incomingParent)
        : CopyStage(in: dir, selected: approval?.folder)
    }
    var pos = checkpoint?.offset ?? 0
    var hash = SHA256()
    var completed = false
    defer {
      if let checkpoint {
        if completed || checkpoint.offset == 0 {
          checkpoint.clean(published: completed)
        } else {
          try? checkpoint.save()
        }
      } else if !completed {
        stage.removeIfUnchanged()
      }
      try? stage.file.close()
    }
    // A pause closes the HTTP request. Verify the assembled file even
    // when every request was a range and none saw the entire payload.
    // Disk checkpoints currently belong to S3 and WebDAV only.
    let dropboxHash =
      profile.kind == .dropbox && profile.browserLogin == true
      ? try DropboxVersion(entry).hash : ""
    var dropboxDigest = dropboxHash.isEmpty ? nil : DropboxDigest()
    try Self.requireLocalSpace(in: dir, bytes: entry.size - pos)
    var last = ContinuousClock.now
    // Report the first block on a long managed copy without waiting for
    // the periodic update. Small files still send only their final count.
    var starting = verifiedCopy && entry.size - pos >= 8 << 20
    await progress(pos, entry.size)
    let dav = profile.kind == .dav && entry.versioned
    // A process may have stopped after saving the last block, before
    // publishing it. Validate even a full-length saved DAV checkpoint.
    var confirmSaved = dav && pos > 0
    var davResponse = entrySequence
    var lane: VersionLane?
    var window = VersionWindow()
    while pos < entry.size || confirmSaved {
      if control.suspended { lane = nil }
      let resumed = try await control.waitIfPaused()
      try checkReadSession(token)
      if resumed && version == nil {
        try await revalidate()
        try checkReadSession(token)
      }
      if let history {
        let offset = pos
        let remaining = entry.size - offset
        // A version GET on the serial volume queue delays every unrelated
        // DiskImages request. Use the existing extra lane alone during
        // interactive reads. Sample a large local restore off that queue too.
        let foreground = diskIsReading
        let first = offset == 0 && remaining >= 2 * VersionWindow.block && profile.usesLocalDisk
        let paired =
          !foreground
          && window.allowsPair(
            remaining: remaining, bandwidth: profile.bandwidth,
            memoryOK: ReadMemory.shared.permitsParallelRead)
        let reserved =
          profile.bandwidth == 0 && (first || foreground || paired) && reserveParallelRead()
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
          async let first = versionData(history, offset: offset, count: VersionWindow.block)
          async let next = extraRange(
            history, offset: offset + Int64(VersionWindow.block), lane: lane)
          parts = try await [first, next]
        } else if let lane {
          parts = [
            try await extraRange(
              history, offset: offset, count: min(VersionWindow.block, Int(remaining)),
              lane: lane)
          ]
        } else {
          parts = [
            try await versionData(
              history, offset: offset, count: min(VersionWindow.block, Int(remaining)))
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
          try stage.append(bytes)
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
        // A successful DAV response includes all saved bytes, even when
        // it resumes an earlier checkpoint. Bind it to the start of the GET.
        var started = dav ? control.pauseSequence : entrySequence
        let opening: StreamTicket?
        if independent {
          // A server export must not use blocks from the mounted disk,
          // the SSD cache, or another client's in-flight response.
          opening = try await independentStream(
            source, entry: entry, range: (dav ? 0 : pos)..<entry.size,
            browsing: false, session: token, control: control, serverFile: serverFile)
        } else if !joined, pos == 0, let shared, let gate = shared.gate {
          joined = true
          opening = try await gate.claim(shared)
          if dav && opening != nil { started = shared.initialSequence }
        } else {
          opening = nil
        }
        var overlap =
          dav && pos > 0
          ? DAVPrefix(size: pos, digest: (checkpoint?.hash ?? hash).finalize()) : nil
        let start = overlap == nil ? pos : 0
        var lastPrefixUpdate: ContinuousClock.Instant?
        if overlap != nil { control.setPhase(.checkingPrefix(checked: 0, saved: pos)) }
        defer {
          // A mismatch, pause or cancellation can exit before reaching
          // the end of the saved bytes. Never leak a phase to another item.
          if overlap != nil { control.setPhase(.transferring) }
        }
        try await consume(
          source, entry: entry, range: start..<entry.size, prepared: opening,
          allowCachedFallback: !independent,
          copyControl: verifiedCopy || dav ? control : nil, session: token, singleDAV: dav
        ) { part in
          try control.checkReading()
          let bytes =
            try overlap?.suffix(
              part, savedCopy: checkpoint != nil && workspace == nil && batchEntry == nil
            ) ?? part
          if let remaining = overlap?.remaining {
            if remaining == 0 {
              overlap = nil
              control.setPhase(.transferring)
            } else if lastPrefixUpdate.map({ $0.duration(to: .now) >= .milliseconds(200) }) ?? true
            {
              control.setPhase(.checkingPrefix(checked: pos - remaining, saved: pos))
              lastPrefixUpdate = .now
            }
          }
          if bytes.isEmpty { return }
          if let checkpoint {
            try checkpoint.append(bytes)
          } else {
            try stage.append(bytes)
            if verifiedCopy || captureOriginalHash || dav { hash.update(data: bytes) }
          }
          if dropboxDigest != nil { bytes.withUnsafeBytes { dropboxDigest?.append($0) } }
          pos += Int64(bytes.count)
          #if DEBUG || MOUNTLY_BENCH
            if let delay = probe?(pos) { try await Task.sleep(for: delay) }
          #endif
          if starting || last.duration(to: .now) >= .milliseconds(200) || pos == entry.size {
            starting = false
            await progress(pos, entry.size)
            last = .now
          }
        }
        guard overlap?.remaining ?? 0 == 0 else { throw Failure(L("Leitura incompleta."), 502) }
        if dav { davResponse = started }
        confirmSaved = false
      } catch is DAVReaderBehind {
        // Continue independently, checking the entire prefix above.
        continue
      } catch is DownloadPaused {
        // Release the producer and connection for long pauses. Resume only
        // if a fresh listing still matches the original source.
        try await control.checkpoint()
        try await revalidate()
      }
    }
    try await control.checkpoint()
    lane = nil
    try checkpoint?.validate()
    if var dropboxDigest, dropboxDigest.finish() != dropboxHash {
      throw DropboxHTTP.changed
    }
    if verifiedCopy { try stage.setModificationDate(entry.modified) }
    if let checkpoint { try checkpoint.save() } else { try stage.file.synchronize() }
    let verified: Data?
    if verifiedCopy {
      let expected = Data((checkpoint?.hash ?? hash).finalize())
      if let required, expected != required.digest { throw required.mismatch }
      if let reviewed = batchReview?.reviewedDigest, expected != reviewed {
        throw OfflineServerCopy.changed(at: path)
      }
      verified = expected
    } else {
      verified = nil
    }
    guard pos == entry.size else { throw Failure(L("Leitura incompleta.")) }
    // A pause during the final listing or digest check invalidates that
    // result. Check the sequence even if pause and resume both happened
    // before the awaiting task got a chance to run.
    var rechecking = false
    while true {
      try await control.checkpoint()
      let observed = control.pauseSequence
      let verification = CopyVerification(control: control, sequence: observed)
      // A local digest and the server's confirmation must belong to
      // the same uninterrupted attempt, including a fast pause/resume.
      defer { rechecking = true }
      try checkReadSession(token)
      try approval?.validate(self, dest)
      do {
        if let verified {
          guard try stage.digest(using: verification) == verified else {
            throw Failure(
              L("A cópia local diverge dos dados recebidos. O destino foi preservado."), 412)
          }
        }
        if version == nil && (batchReview == nil || rechecking) {
          guard
            try await revalidate(
              fresh: batchEntry == nil || rechecking, during: observed
            ) == observed,
            try control.ready(since: observed)
          else { continue }
          // A timestamp and length cannot detect a splice. A saved digest
          // verifies the entire version independently. EditSession itself
          // verifies batches before publication.
          // An unchanged DAV ETag cannot prove that the last response
          // survived a pause after its final byte. Recheck the whole file
          // only across that gap. Folders enforce this in their batch.
          let staleDAV = dav && davResponse != observed
          let unversioned = required == nil && !entry.versioned && profile.kind != .demo
          if batchEntry == nil && (staleDAV || unversioned) {
            let digest = try await readCopySourceOnce(
              source, entry: entry, session: token, control: control, serverFile: serverFile)
            guard try control.ready(since: observed) else { continue }
            guard try digest == (verified ?? stage.digest(using: verification)) else {
              throw required?.mismatch ?? Failure(L("Arquivo modificado durante a cópia."), 412)
            }
            try await revalidate(during: observed)
          }
        }
      } catch is DownloadPaused {
        continue
      }
      #if DEBUG
        control.verifiedSourceForTesting()
      #endif
      try checkReadSession(token)
      try required?.validate()
      try batchReview?.validate(self)
      try approval?.validate(self, dest)
      if try control.ready(since: observed) { break }
    }
    if let checkpoint {
      try checkpoint.publish(to: dest, target: target, selected: approval?.folder)
    } else if incoming {
      try stage.validate()
      guard stage.stamp.modified.bytes == entry.size else { throw CopyNode.changed }
    } else {
      try stage.publish(to: dest, size: entry.size, target: target, selected: approval?.folder)
    }
    completed = true
    return (captureOriginalHash ? (verified ?? Data(hash.finalize())) : nil, stage.stamp)
  }

  /// Used after a fresh metadata check, before publishing any destination.
  /// Cancelling a read is safe here. The separate verification following
  /// a remote mutation must still establish what the server committed.
  func copySourceDigest(
    _ path: String, entry: Entry, session: UInt64, control: DownloadControl,
    serverFile: OfflineServerCopy? = nil
  ) async throws -> Data {
    while true {
      do {
        return try await readCopySourceOnce(
          path, entry: entry, session: session, control: control, serverFile: serverFile)
      } catch is DownloadPaused {
        try await control.checkpoint()
        if let serverFile {
          try await serverFile.confirm(self, control: control)
        } else {
          try await copyFile(path, matching: entry, session: session, control: control)
        }
      }
    }
  }

  /// A pause invalidates any partial evidence. Batch callers handle it
  /// at the batch boundary so a resumed file is not fetched twice.
  func readCopySourceOnce(
    _ path: String, entry: Entry, session: UInt64, control: DownloadControl,
    serverFile: OfflineServerCopy? = nil
  ) async throws -> Data {
    let sequence = control.pauseSequence
    try control.checkReading()
    try checkReadSession(session)
    guard profile.kind.web || profile.kind.usesRename else {
      return try await Data(verifyUpload(path, entry: entry, session: session))
    }
    let size = entry.size
    guard size >= 0 else { throw Failure(L("Leitura incompleta."), 502) }
    guard size > 0 else { return Data(SHA256.hash(data: Data())) }
    defer { control.setPhase(.transferring) }
    control.setPhase(.checkingServer(checked: 0, size: size))
    // Pinned objects must not reuse a cached range. An unversioned
    // short read already uses one uncached request on the regular
    // connection. Keep its transport warm across small files.
    let ticket: StreamTicket?
    if serverFile != nil || entry.versioned || size >= 2 << 20 {
      ticket = try await independentStream(
        path, entry: entry, range: 0..<size, browsing: false, session: session, control: control,
        serverFile: serverFile
      )
    } else {
      ticket = nil
    }
    var hash = SHA256()
    var count: Int64 = 0
    var last = ContinuousClock.now
    try await consume(
      path, entry: entry, range: 0..<size, prepared: ticket, allowCachedFallback: false,
      copyControl: control, session: session
    ) { block in
      hash.update(data: block)
      count += Int64(block.count)
      if last.duration(to: .now) >= .milliseconds(200) {
        control.setPhase(.checkingServer(checked: count, size: size))
        last = .now
      }
    }
    guard try control.ready(since: sequence) else { throw DownloadPaused() }
    guard count == size else { throw Failure(L("Leitura incompleta."), 502) }
    return Data(hash.finalize())
  }
}
