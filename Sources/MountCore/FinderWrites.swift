import Foundation

/// Write requests from one mounted volume. The read path does not need
/// an upload identifier, disk reservation or a trip through the lock actor.
struct FinderWrites: Sendable {
  let storage: Storage
  let journalRoot: URL
  let versions: FinderVersions?
  let events: @Sendable (UploadEvent) -> Void
  let checkpoints = FinderCheckpoints()
  private let locks = FinderLocks()

  init(
    storage: Storage, journalRoot: URL, versions: FinderVersions?,
    events: @escaping @Sendable (UploadEvent) -> Void
  ) {
    self.storage = storage
    self.journalRoot = journalRoot
    self.versions = versions
    self.events = events
  }

  /// One instance per request. Mark the phase before the next operation
  /// can fail, even if the client goes away during request parsing.
  struct Attempt {
    var id: UUID?
    var path = ""
    var writeRefresh: FinderWriteRefresh?
    var unfinished: HTTP.Body?
    var pending = false
    var verified = false
    var recovery: FinderRecovery?
  }

  func report(_ error: Error, attempt: Attempt) {
    let stage: UploadEvent.Stage =
      attempt.pending
      ? .failed(error.localizedDescription) : .refused(error.localizedDescription)
    events(
      UploadEvent(
        id: attempt.id ?? UUID(), path: attempt.path, stage: stage,
        localCopyVerified: attempt.verified, recovery: attempt.recovery))
  }

  private func requireRead(
    _ path: String, file: FinderLocks.File
  ) async throws {
    guard !file.initial, !file.transient,
      let delivered = try versions?.reviewed(path, entry: file.entry, session: file.session)
    else { return }
    if let original = file.digest, original != delivered.digest {
      throw FinderVersions.documentChanged
    }
    // A peer can preserve both size and date after the last close.
    try await storage.requireFinderContent(file, matching: delivered)
  }

  func inspectedEmpty(
    _ path: String, entry: Entry, session: UInt64, since start: ContinuousClock.Instant
  ) async {
    await locks.inspectedEmpty(path, entry: entry, session: session, since: start)
  }

  func lock(
    _ io: HTTP, path: String, headers h: [String: String], native webDAVFS: Bool,
    session readSession: UInt64
  ) async throws {
    let (token, expected) = try await locks.acquire(path, h["if"], native: webDAVFS)
    // Fail before opening the file. Some copy engines disregard a
    // close error, even when WebDAVFS has already reported a conflict.
    // A native write to an existing file need not start with a PUT.
    if webDAVFS && h["if"] == nil {
      do {
        if let expected, expected.origin != .preview {
          try await expected.verify(on: storage)
          if expected.extractedAt != nil, versions?.archiveRead(path, file: expected) != nil {
            try await locks.restrictToMetadata(path, token: token)
          } else {
            try await requireRead(path, file: expected)
          }
        } else {
          let original = try await FinderLocks.File.open(
            path, on: storage, session: readSession, versions: versions, afterPreview: expected)
          try await locks.pin(path, token: token, original: original)
        }
      } catch {
        let preview = error as? FinderLocks.File.Preview
        let error: any Error = preview?.cause ?? error
        let failure = error as? Failure
        await locks.refuseOpen(
          path, token: token, protect: failure?.status == 412, preview: preview?.file)
        let incomplete = failure?.incompleteFinderRead == true
        events(
          UploadEvent(
            id: UUID(), path: path,
            stage: incomplete ? .openingBlocked : .refused(error.localizedDescription)))
        throw error
      }
    }
    let body =
      "<D:prop xmlns:D=\"DAV:\"><D:lockdiscovery><D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope><D:depth>0</D:depth><D:timeout>Second-600</D:timeout><D:locktoken><D:href>\(token)</D:href></D:locktoken></D:activelock></D:lockdiscovery></D:prop>"
    try await io.respond(
      200, ["Lock-Token": "<\(token)>", "Content-Type": "application/xml"], Data(body.utf8))
  }

  func unlock(_ io: HTTP, path: String, headers h: [String: String], session readSession: UInt64)
    async throws
  {
    if let record = checkpoints.value(path, session: readSession),
      let journal = record.waiting
    {
      // Even a truly empty file named ._Folder must reach the server
      // if it was closed without any recognizable progress metadata.
      let requestID = UUID()
      do {
        guard
          let update = try await locks.begin(
            path, h["lock-token"], native: true, request: requestID),
          update.file.transient, update.file.entry == record.original.entry,
          let entry = try await storage.apply(
            .put(journal.file, nil), to: update.file.path,
            expected: update.file.digest, session: update.file.session, journal: journal)
        else { throw Failure(L("Destino modificado."), 412) }
        let result = FinderLocks.File(
          path: update.file.path, entry: entry,
          digest: update.file.digest, session: update.file.session, initial: false)
        try await locks.confirm(path, update: update, result: result)
        checkpoints.remove(path)
      } catch {
        try? journal.recordFailure(error)
        try? await locks.release(path, h["lock-token"])
        events(
          UploadEvent(id: requestID, path: path, stage: .failed(error.localizedDescription)))
        throw error
      }
    }
    try await locks.release(path, h["lock-token"])
    try await io.respond(204)
  }

  /// A nested directory in this mount's AppKit scratch folder is a
  /// multi-file save. Only a new, single-level package may be staged.
  func makeDirectory(
    _ path: String, native: Bool, session: UInt64, conditions: HTTPConditions
  ) async throws {
    var creation = conditions
    var saving: FinderPackageSave?
    if native, let folder = checkpoints.saveFolder(parent(path), session: session),
      let document = FinderDocumentSave.destination(path)
    {
      do {
        guard storage.profile.kind.usesRename || storage.profile.kind == .dav,
          let package = FinderPackageSave(path, session: session), !conditions.needsCurrentEntry,
          let name = document.remoteName
        else { throw FinderDocumentSave.packageRefused }
        let sidecar = parent(document).appendingRemote("._" + name)
        for target in [document, sidecar] {
          let (resolved, item) = try await storage.resolvedItem(
            target, fresh: true, session: session)
          guard item == nil, target.utf8.elementsEqual(resolved.utf8) else {
            throw FinderDocumentSave.packageRefused
          }
          _ = try versions?.reviewed(target, entry: nil, session: session)
        }
        try folder.prepare(package)
        saving = package
      } catch {
        checkpoints.protectPackage(document)
        folder.refusedPackage(at: path)
        report(error, attempt: .init(path: document))
        throw error
      }
    } else if native {
      guard !checkpoints.protectsCleanup(parent(path)) else {
        throw FinderDocumentSave.packageRefused
      }
      creation.finderSaveFolder = FinderSaveFolder(path)
    }
    try await storage.apply(.mkdir, to: path, conditions: creation, session: session)
    saving?.created()
    if native {
      checkpoints.createdFolder(path, session: session, save: creation.finderSaveFolder)
    }
  }

  func put(
    _ io: HTTP, path: String, headers h: [String: String], native webDAVFS: Bool,
    session readSession: UInt64, conditions: HTTPConditions, body: HTTP.Body,
    expectsContinue: Bool, attempt: inout Attempt
  ) async throws {
    let requestID = UUID()
    attempt.id = requestID
    attempt.path = path
    let update = try await locks.begin(
      path, h["if"], native: webDAVFS, request: requestID, allowFinalFlush: body.size != 0)
    do {
      try await receive(
        io, requestID: requestID, lockPath: path, update: update, headers: h,
        native: webDAVFS, session: readSession, conditions: conditions,
        body: body, expectsContinue: expectsContinue, attempt: &attempt)
    } catch {
      // A final flush has no later UNLOCK to retire its private lease.
      // Release records the failure and blocks automatic cleanup.
      if let update, update.afterUnlock { try? await locks.release(path, update.token) }
      if webDAVFS && update == nil && attempt.pending { await locks.refuseCleanup(path) }
      throw error
    }
  }

  private func receive(
    _ io: HTTP, requestID: UUID, lockPath: String, update: FinderLocks.Update?,
    headers h: [String: String], native webDAVFS: Bool, session readSession: UInt64,
    conditions: HTTPConditions, body: HTTP.Body, expectsContinue: Bool, attempt: inout Attempt
  ) async throws {
    let token = update?.file.session ?? readSession
    let creating =
      webDAVFS && body.size == 0 && h["if"] == nil && !conditions.needsCurrentEntry
    let (path, prior): (String, Entry?)
    if let file = update?.file {
      // Preserve the bytes before failing on a stale session or conflict.
      // Storage.apply rechecks this expectation before any publication.
      (path, prior) = (file.path, file.transient ? nil : file.entry)
    } else if creating {
      (path, prior) = (try await storage.finderCreationPath(lockPath, session: token), nil)
    } else {
      (path, prior) = try await storage.resolvedItem(
        lockPath, fresh: conditions.needsCurrentEntry, session: token)
    }
    let placeholder = checkpoints.value(path, session: token)
    if let placeholder {
      guard update?.file.transient == true, placeholder.original.entry == update?.file.entry
      else { throw Failure(L("Destino modificado."), 412) }
    }
    try conditions.require(placeholder?.entry ?? prior)
    let unbound = webDAVFS && update == nil && !creating && !conditions.needsCurrentEntry
    var baseline: Data?
    // Freeze the DAV precondition before consuming the Mac's PUT.
    // Some servers reuse the ETag after an in-place replacement.
    if let update {
      baseline = update.file.transient ? nil : update.file.digest
    } else if !unbound, let prior, !prior.versioned || storage.profile.kind == .dav {
      baseline = try await Data(storage.verifyUpload(path, entry: prior, session: token))
    } else {
      baseline = nil
    }
    let document =
      webDAVFS && update?.file.origin == .created
      ? FinderDocumentSave.candidate(path, session: token, folders: checkpoints) : nil
    var wrapper: FinderSaveFolder?
    var package: FinderPackageSave?
    if webDAVFS, path.utf8.contains(UInt8(ascii: "(")),
      FinderPackageSave.proposedMember(path) != nil, checkpoints.protectsCleanup(path)
    {
      guard let active = checkpoints.saveFolder(parent(parent(path)), session: token),
        let owner = active.package(at: parent(path), session: token), document == nil
      else { throw FinderDocumentSave.packageRefused }
      wrapper = active
      package = owner
      try owner.begin(path, creating: creating, replacing: update?.file)
    }
    let provisional = creating || document != nil || package != nil
    let saveFolder = document == nil ? nil : checkpoints.saveFolder(parent(path), session: token)
    let journal = try Journal(
      profile: storage.profile, path: path, size: body.size,
      version: prior?.etag ?? "", base: journalRoot)
    attempt.pending = true
    events(UploadEvent(id: requestID, path: path, stage: .receiving, provisional: provisional))
    let report = UploadReporter { [events] value in
      events(UploadEvent(id: requestID, path: path, stage: .progress(value)))
    }
    let file = try JournalWriter(journal, progress: report.step(.receiving))
    if expectsContinue { try await io.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
    let expected = try await io.consume(body, to: file)
    attempt.unfinished = nil
    try file.finish()
    try journal.beginUpload(expected)
    do {
      // Even an unexpected PUT under an attribute-only lock remains
      // recoverable locally. Never offer these bytes to the remote.
      guard update?.metadataOnly != true else { throw FinderVersions.documentChanged }
      if creating,
        let marker = try await checkpoints.reserve(
          path, session: token, journal: journal, digest: expected, storage: storage)
      {
        try await locks.remember(lockPath, creation: marker)
        events(UploadEvent(id: requestID, path: path, stage: .confirmed, provisional: true))
        try? await io.respond(201)
        return
      }
      if webDAVFS, let update, file.count == FinderCheckpoints.length,
        try await checkpoints.stage(
          update.file, journal: journal, digest: expected, storage: storage)
      {
        try await locks.confirm(lockPath, update: update, result: update.file.reopened)
        try journal.confirmed()
        events(UploadEvent(id: requestID, path: path, stage: .confirmed, provisional: true))
        try? await io.respond(204)
        return
      }
      if unbound, prior == nil {
        _ = try versions?.reviewed(lockPath, entry: nil, session: token)
      }
      if unbound, let prior {
        // No lock or preceding close attests to the previous file. Seal
        // this edit before checking the last GET so that a stale writer
        // can still recover it locally, even if the Mac ignores the error.
        guard let delivered = try versions?.reviewed(lockPath, entry: prior, session: token)
        else { throw FinderVersions.documentChanged }
        let original = FinderLocks.File(
          path: path, entry: prior, digest: delivered.digest, session: token, initial: false)
        try await storage.requireFinderContent(original, matching: delivered)
        baseline = delivered.digest
      }
      // A second flush may race an edit with the same length,
      // timestamp and even DAV ETag. Verify after sealing our bytes
      // and before creating any remote stage. StagedPut will check
      // the original again before displacing it.
      if let update, let prior, prior.size > 0,
        !prior.versioned || storage.profile.kind == .dav,
        try await storage.comparisonDigest(
          path, entry: prior, session: token, streamOnly: prior.size > 4 << 20
        ) != update.file.digest
      {
        throw Failure(L("Destino modificado."), 412)
      }
      var conditions = conditions
      conditions.finderSaveFolder = saveFolder
      conditions.packageMember = package
      let entry = try await storage.apply(
        .put(journal.file, prior), to: path, expected: expected, baseline: baseline,
        conditions: placeholder == nil ? conditions : nil, session: token, journal: journal,
        progress: report,
        finderCreation: update?.file.initial == true
          || (webDAVFS && update?.file.entry.name.hasPrefix("._") == true))
      checkpoints.remove(path)
      if creating || update != nil || unbound {
        guard let entry else { throw Failure(L("Destino modificado."), 412) }
        var file = FinderLocks.File(
          path: path, entry: entry, digest: expected, session: token, initial: creating)
        if let update {
          if let document {
            try journal.awaitDocument(document, digest: expected)
            file.document = FinderDocumentSave.Stage(
              journal, proposed: document, folder: saveFolder)
            checkpoints.completedSave(saveFolder, session: token)
          }
          try await locks.confirm(lockPath, update: update, result: file)
          // A later verified flush supersedes a previous provisional PUT.
          // The last one is kept until the editor's final MOVE succeeds.
          try? update.file.document?.take()?.confirmed()
        } else if creating {
          try await locks.remember(lockPath, creation: file)
        } else {
          try await locks.closedAfterWrite(lockPath, file: file)
        }
        if let package, let member = FinderPackageSave.proposedMember(path) {
          try journal.awaitDocument(member, digest: expected)
          try package.accepted(.init(path: path, entry: entry, digest: expected, journal: journal))
          checkpoints.completedSave(wrapper, session: token)
        }
        versions?.advanced(lockPath, entry: entry, digest: expected, session: token)
      }
    } catch {
      if let record = retainFailure(journal, digest: expected, error: error) {
        attempt.verified = true
        if !provisional {
          attempt.recovery = FinderRecovery(verified: record, bytes: file.count)
        }
      }
      throw error
    }
    if document == nil && package == nil { try journal.confirmed() }
    var needsFinderRefresh = false
    if !provisional, let refresh = attempt.writeRefresh {
      needsFinderRefresh = !(await refresh.run())
    }
    events(
      UploadEvent(
        id: requestID, path: path, stage: .confirmed, provisional: provisional,
        confirmedBytes: provisional ? nil : file.count, needsFinderRefresh: needsFinderRefresh))
    // An incomplete editor sequence remains recoverable under both names.
    try? await io.respond(prior == nil && placeholder == nil ? 201 : 204)
  }

  private func retainDocument(
    _ journal: Journal?, file: FinderLocks.File?, target: String, error: Error
  ) async -> Bool {
    guard let journal, let file, let digest = file.digest,
      retainFailure(journal, digest: digest, error: error) != nil
    else { return false }
    if let metadata = await locks.failedDocumentAttributes(file, target: target) {
      // A missing pair never turns a failed save into a success. The
      // independently sealed originals remain available for export.
      try? journal.pairDocument(with: metadata, for: storage.profile)
      return verifyFailure(journal, digest: digest) != nil
    }
    return true
  }

  private func retainFailure(_ journal: Journal, digest: Data, error: Error) -> PendingUpload? {
    if (try? PendingUpload(folder: journal.folder).documentDestination) == nil {
      try? journal.recordFailure(error)
    }
    return verifyFailure(journal, digest: digest)
  }

  private func verifyFailure(_ journal: Journal, digest: Data) -> PendingUpload? {
    guard let job = try? PendingUpload(folder: journal.folder),
      job.canRecover || job.documentDestination != nil,
      job.sealedUpload == digest,
      (try? journal.files.requireVerified(journal.file, digest: digest)) != nil
    else { return nil }
    return job
  }

  func delete(
    _ io: HTTP, path: String, headers h: [String: String], native webDAVFS: Bool,
    session readSession: UInt64, conditions: HTTPConditions
  ) async throws {
    let requestID = UUID()
    if webDAVFS, let main = FinderAtomicCompanion.main(path) {
      do {
        if let transfer = try await locks.beginCompanion(
          path, session: readSession, unconditional: h["if"] == nil && !conditions.needsCurrentEntry
        ) {
          var move = conditions
          move.finderFile = transfer.file
          move.finderMove = transfer
          do {
            try await storage.apply(
              .move(transfer.target), to: path, conditions: move, session: readSession,
              moveRoot: journalRoot)
            try await locks.finishMove(transfer)
          } catch {
            await locks.cancelMove(transfer, failed: true)
            throw error
          }
          try await io.respond(204)
          return
        }
      } catch {
        events(
          UploadEvent(
            id: requestID, path: main,
            stage: .saveAttributesFailed(error.localizedDescription)))
        throw error
      }
    }
    let file = try await locks.mutation(path, h["if"])
    let protect = storage.profile.protectFinderDeletes == true
    if let marker = checkpoints.value(path, session: readSession) {
      guard let file, file.transient, marker.original.entry == file.entry else {
        throw Failure(L("Destino modificado."), 412)
      }
      try conditions.require(marker.entry)
      try await file.verify(on: storage)
      checkpoints.remove(path)
      await locks.removed(path, previous: file)
      try await io.respond(204)
      return
    }
    guard file?.transient != true else { throw Failure(L("Destino modificado."), 412) }
    // Finder tries to delete and recreate a new reservation before
    // filling it. Refuse the DELETE, leaving the server untouched.
    // Finder can still write under the original expectation.
    if webDAVFS, protect || storage.profile.kind == .s3, !conditions.needsCurrentEntry,
      h["if"] == nil, let file, file.reservedAt != nil,
      await locks.resumeAfterRefusal(path, file: file, checkpoints: checkpoints)
    {
      do {
        try await file.verify(on: storage)
      } catch {
        await locks.refuseCleanup(path)
        report(error, attempt: .init(id: requestID, path: path))
        throw error
      }
      try await io.respond(403)
      return
    }
    let nativeCleanup = webDAVFS && h["if"] == nil && !conditions.needsCurrentEntry
    var conditions = conditions
    conditions.finderFile = file
    if nativeCleanup, file == nil,
      let folder = checkpoints.saveFolder(path, session: readSession)
    {
      // Only a proven document save or an empty, refused package wrapper
      // may retire. A user's deletion policy still covers all children.
      guard folder.beginCleanup() else { throw Storage.deleteBlocked }
      conditions.finderSaveFolder = folder
      do {
        try await storage.apply(
          storage.profile.kind == .s3 ? .delete : .move(folder.archive), to: path,
          conditions: conditions, session: readSession)
      } catch {
        events(
          UploadEvent(
            id: requestID, path: path, stage: .saveFolderFailed(error.localizedDescription)))
        throw error
      }
      checkpoints.forgetFolder(path)
      await locks.removed(path, previous: nil)
      try await io.respond(204)
      return
    }
    // AppKit can enumerate the directory and DELETE each child,
    // including ones never uploaded by this client, then retry on wake.
    if checkpoints.protectsCleanup(path) { throw Storage.deleteBlocked }
    let archiveRecord =
      nativeCleanup
      && file?.isEmptyArchiveRecord(at: path, session: readSession) == true
    if protect, archiveRecord, let file, let digest = file.digest {
      // Keep the record in place. A change since our MOVE or a lost
      // connection must retain the normal, visible refusal.
      let stage: UploadEvent.Stage
      do {
        try await file.verify(on: storage)
        try await storage.requireFinderContent(file, matching: FinderDelivery(digest: digest))
        stage =
          checkpoints.archiveFolder(parent(path), session: readSession, recording: true)
          ? .archiveMetadataKept : .deletionBlocked
      } catch {
        stage = .deletionBlocked
      }
      events(UploadEvent(id: requestID, path: path, stage: stage))
      throw Storage.deleteBlocked
    }
    // With the explicit deletion block no remote action is possible.
    // Don't report a failed recycle attempt or suggest a nonexistent trash.
    if protect && storage.profile.kind.usesRename {
      events(UploadEvent(id: requestID, path: path, stage: .deletionBlocked))
      throw Storage.deleteBlocked
    }
    if protect { events(UploadEvent(id: requestID, path: path, stage: .retaining)) }
    do {
      if let saved = try await storage.deleteFromFinder(
        path, ifMatch: conditions.singleStrongMatch, versions: versions,
        conditions: conditions, webDAVFS: webDAVFS)
      {
        events(UploadEvent(id: requestID, path: path, stage: .retained(saved)))
      }
    } catch {
      if protect {
        let reason = error.localizedDescription
        let stage: UploadEvent.Stage =
          (error as? Failure)?.requiresFinderReview == true
          ? .retentionReview(reason) : .retentionFailed(reason)
        events(UploadEvent(id: requestID, path: path, stage: stage))
      } else if storage.profile.kind == .s3 {
        // A compatible bucket can version the files but omit a version
        // for an empty directory marker. Never delete without history.
        let scratch =
          nativeCleanup && file == nil
          && (error as? Failure)?.missingMarkerVersion == true
          && checkpoints.archiveFolder(path, session: readSession)
        let stage: UploadEvent.Stage =
          scratch
          ? .archiveMetadataKept : .s3DeletionFailed(error.localizedDescription)
        events(UploadEvent(id: requestID, path: path, stage: stage))
      }
      throw error
    }
    if archiveRecord {
      _ = checkpoints.archiveFolder(parent(path), session: readSession, recording: true)
    }
    checkpoints.remove(path)
    checkpoints.forgetFolder(path)
    await locks.removed(path, previous: conditions.finderFile)
    try await io.respond(204)
  }

  func move(
    _ io: HTTP, path: String, to dest: String, headers h: [String: String],
    session readSession: UInt64, conditions: HTTPConditions
  ) async throws {
    let requestID = UUID()
    var conditions = conditions
    if checkpoints.value(path, session: readSession) != nil
      || checkpoints.value(dest, session: readSession) != nil
    {
      throw Failure(L("Bloqueado."), 423)
    }
    if storage.profile.protectFinderDeletes == true,
      S3Trash.original(dest) != nil
        || dest.remoteParts.contains(where: {
          [".trashes", ".trash"].contains($0.lowercased())
            || $0.lowercased().hasPrefix(".trash-")
        })
    {
      throw Storage.deleteBlocked
    }
    let candidate = FinderDocumentSave.recognizes(
      path, to: dest, headers: h, session: readSession, folders: checkpoints)
    let saveFolder = candidate ? checkpoints.saveFolder(parent(path), session: readSession) : nil
    let package = saveFolder?.package(at: path, session: readSession)
    let staged = package ?? checkpoints.stagedPackage(at: path)
    var acknowledged = false
    defer {
      if !acknowledged, let staged {
        checkpoints.protectPackage(staged.target)
        staged.invalidate()
      }
    }
    if staged != nil && package == nil { throw FinderVersions.documentChanged }
    let transfer: FinderLocks.Move
    do {
      transfer = try await locks.beginMove(
        path, to: dest, header: h["if"], reviewing: candidate ? versions : nil,
        associated: saveFolder?.pair(for: dest))
    } catch let conflict as FinderLocks.RefusedDocument {
      let journal =
        conflict.journal
        ?? (try? FinderDocumentSave.emptyJournal(
          for: conflict.file, target: dest, profile: storage.profile, root: journalRoot))
      let verified = await retainDocument(
        journal, file: conflict.file, target: dest, error: conflict.failure)
      events(
        UploadEvent(
          id: requestID, path: dest, stage: .failed(conflict.failure.localizedDescription),
          localCopyVerified: verified))
      throw conflict.failure
    }
    conditions.finderFile = transfer.file
    conditions.finderMove = transfer
    let protect = storage.profile.kind == .s3
    if transfer.save != nil || package != nil {
      events(UploadEvent(id: requestID, path: dest, stage: .receiving))
    } else if protect {
      events(UploadEvent(id: requestID, path: path, stage: .moving))
    }
    do {
      if let package {
        guard package.target.utf8.elementsEqual(dest.utf8), transfer.file == nil,
          transfer.save == nil, !conditions.needsCurrentEntry
        else { throw FinderDocumentSave.packageRefused }
        let publication = try package.seal()
        try await locks.reserveClosedMembers(publication, movingWith: transfer)
        _ = try versions?.reviewed(dest, entry: nil, session: readSession)
        conditions.packagePublication = publication
      }
      // A reverse MOVE during cleanup can displace the original into a
      // temporary folder. Only a witnessed publication may leave one.
      if checkpoints.protectsCleanup(dest)
        || (checkpoints.protectsCleanup(path)
          && (saveFolder == nil || (transfer.save == nil && conditions.packagePublication == nil)))
      {
        throw Storage.deleteBlocked
      }
      if let save = transfer.save, let file = transfer.file, file.emptyDocument == dest {
        try save.prepareEmpty(file, profile: storage.profile, root: journalRoot)
      }
      try await storage.apply(
        .move(dest), to: path, conditions: conditions, session: readSession,
        moveRoot: journalRoot)
      checkpoints.forgetFolder(path)
      checkpoints.remove(path)
      try transfer.confirmDocument()
      try conditions.packagePublication?.confirmed()
      if let landed = transfer.verified, let digest = landed.digest {
        versions?.advanced(dest, entry: landed.entry, digest: digest, session: readSession)
      }
      try await locks.finishMove(transfer)
      if transfer.save == nil {
        // An ordinary verified rename of a candidate is not a replacement.
        try? transfer.file?.document?.take()?.confirmed()
      }
      if transfer.save != nil || package != nil {
        saveFolder?.moved(path, to: dest, pair: transfer.save?.companion)
        checkpoints.completedSave(saveFolder, session: readSession)
        events(UploadEvent(id: requestID, path: dest, stage: .confirmed))
      } else if protect {
        events(UploadEvent(id: requestID, path: path, stage: .moved))
      }
    } catch {
      await locks.cancelMove(transfer, failed: true)
      if error is FinderDocumentSave.WouldDisplacePackage {
        let refusal = FinderDocumentSave.packageRefused
        report(refusal, attempt: .init(id: requestID, path: path))
        throw refusal
      }
      if let save = transfer.save {
        let verified = await retainDocument(
          save.journal, file: transfer.file, target: dest, error: error)
        events(
          UploadEvent(
            id: requestID, path: dest, stage: .failed(error.localizedDescription),
            localCopyVerified: verified))
      } else if package != nil {
        events(UploadEvent(id: requestID, path: dest, stage: .failed(error.localizedDescription)))
      } else if protect {
        events(
          UploadEvent(
            id: requestID, path: path, stage: .moveFailed(error.localizedDescription)))
      }
      throw error
    }
    try await io.respond(201)
    acknowledged = true
  }
}
