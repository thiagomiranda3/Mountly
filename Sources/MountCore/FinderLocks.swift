import Foundation
import Synchronization

/// WebDAVFS creates an empty file, obtains a lock and then sends the data
/// under that lock. Finder can also unlock, delete and re-create the empty
/// entry before sending a single byte. Bind both paths to the exact file
/// the Mac just created. No timers or background refresh.
actor FinderLocks {
  struct File: Sendable {
    let path: String
    let entry: Entry
    /// A versioned S3 object opened in place can use conditional
    /// publication without downloading the entire object on open.
    /// Other providers must carry a digest of the original bytes.
    let digest: Data?
    let session: UInt64
    let initial: Bool
    enum Origin { case opened, created, written }
    var origin: Origin = .opened
    var document: FinderDocumentSave.Stage?
    // Set only for a fresh creation opened under a native lock. A
    // subsequent PUT supplies its own stage and clears this evidence.
    var emptyDocument: String?
    var transient = false
    var reservedAt: ContinuousClock.Instant?

    func isDocument(for target: String) -> Bool {
      emptyDocument == target || document?.proposed == target
    }

    var reopened: Self {
      Self(
        path: path, entry: entry, digest: digest, session: session, initial: false,
        origin: origin, document: document, emptyDocument: emptyDocument, transient: transient,
        reservedAt: reservedAt)
    }

    static func open(
      _ path: String, on storage: Storage, session: UInt64, versions: FinderVersions?
    ) async throws -> Self {
      let (remote, entry) = try await storage.resolvedFile(path, fresh: true, session: session)
      if let review = try versions?.reviewed(path, entry: entry, session: session) {
        let file = Self(
          path: remote, entry: entry, digest: review.digest, session: session, initial: false)
        try await storage.requireFinderContent(file, matching: review)
        return file
      }
      let digest: Data?
      if storage.profile.kind == .s3 && entry.versioned {
        digest = nil
      } else {
        digest = try await storage.comparisonDigest(
          remote, entry: entry, session: session, streamOnly: entry.size > 4 << 20)
      }
      try storage.checkReadSession(session)
      return Self(path: remote, entry: entry, digest: digest, session: session, initial: false)
    }

    func verify(on storage: Storage) async throws {
      let fresh = try await storage.resolvedItem(path, fresh: true, session: session)
      guard fresh.0.utf8.elementsEqual(path.utf8), fresh.1 == (transient ? nil : entry) else {
        throw Failure(L("Destino modificado."), 412)
      }
    }
  }

  struct Update: Sendable {
    let token: String
    let file: File
    let request: UUID
    var afterUnlock = false
  }
  /// A MOVE and its final receipt must refer to the same two names.
  /// An open native descriptor can be flushed or unlocked under its new
  /// name as soon as the 201 is sent. Reserve both paths across the await.
  final class Move: Sendable {
    let source: String
    let target: String
    let file: File?
    let save: FinderDocumentSave?
    // A failed candidate may provoke a compensating MOVE even if it
    // never qualified to replace anything (for example after expiry).
    fileprivate let protectCleanup: Bool
    private let result = Mutex<File?>(nil)
    var verified: File? { result.withLock { $0 } }

    fileprivate init(
      source: String, target: String, file: File?, save: FinderDocumentSave?, protectCleanup: Bool
    ) {
      self.protectCleanup = protectCleanup
      self.save = save
      self.source = source
      self.target = target
      self.file = file
    }

    /// Close the journal outside the actor but while both paths are
    /// still reserved. A local failure after a successful remote write
    /// must not allow AppKit to move the published document away.
    func confirmDocument() throws {
      guard let save else { return }
      guard verified != nil, let journal = save.journal else {
        throw FinderVersions.documentChanged
      }
      try journal.confirmed()
    }

    func confirm(_ resolved: String, entry: Entry) throws {
      guard let file, !entry.directory, resolved == target, entry.size == file.entry.size,
        let name = resolved.remoteName, entry.name.utf8.elementsEqual(name.utf8),
        file.digest != nil || entry.versioned
      else { throw Failure(L("Destino modificado."), 412) }
      let moved = File(
        path: resolved, entry: entry, digest: file.digest, session: file.session, initial: false,
        origin: file.origin == .opened ? .opened : .written)
      try result.withLock {
        guard $0 == nil else { throw Failure(L("Destino modificado."), 412) }
        $0 = moved
      }
    }
  }

  private var moving = [String: Move]()

  /// A rejected target lock is a save failure too. Hand off the sealed
  /// stage before the native client can retry either name.
  struct RefusedDocument: Error {
    let failure: Failure
    let journal: Journal?
    let file: File
    let digest: Data
  }

  func beginMove(
    _ path: String, to target: String, header: String?, reviewing: FinderVersions? = nil,
    now: ContinuousClock.Instant = .now
  ) throws -> Move {
    guard path != target else { throw blocked }
    var file: File?
    var save: FinderDocumentSave?
    do {
      file = try mutation(path, header, now: now)
      guard file?.transient != true else { throw blocked }
      guard moving[target] == nil, (items[target]?.expires ?? now) <= now else { throw blocked }
      // Overwrite:F, a lost session or an expired directory claim must
      // not turn a known editor save into an ordinary unguarded rename.
      // It still needs both cleanup holds if the client tries to unwind.
      if reviewing == nil, file?.isDocument(for: target) == true { throw changed }
      if let reviewing, let file, file.origin == .created, file.digest != nil {
        guard !file.initial || file.emptyDocument == target else { throw changed }
        let prior = try previous(target, now: now)
        guard prior?.failed != true, prior?.closed != false else { throw changed }
        save = FinderDocumentSave(
          target: target, versions: reviewing, previous: prior?.file, journal: file.document?.take()
        )
      }
    } catch let failure as Failure {
      // A missing token can fail the *source* check before mutation()
      // returns. Inspect the active stage only for local recovery. Never
      // authorize a move, detach an ongoing PUT, or take a journal twice.
      if file == nil, moving[path] == nil, let lock = items[path], lock.expires > now,
        !lock.failed, lock.request == nil
      {
        file = lock.file
      }
      let editor = file?.isDocument(for: target) == true
      guard reviewing != nil || editor else { throw failure }
      // AppKit may issue DELETE(temp) and MOVE(original, secondTemp)
      // after a refusal, even after a successful intervening UNLOCK.
      if moving[path] == nil { refuseCleanup(path, now: now) }
      if moving[target] == nil { refuseCleanup(target, now: now) }
      guard editor, let file, let digest = file.digest else { throw failure }
      throw RefusedDocument(
        failure: failure, journal: file.document?.take(), file: file, digest: digest)
    }
    let move = Move(
      source: path, target: target, file: file, save: save, protectCleanup: reviewing != nil)
    moving[path] = move
    moving[target] = move
    return move
  }

  func cancelMove(_ move: Move, failed: Bool = false) {
    // Foundation may attempt the reverse MOVE or DELETE both paths on
    // failure. Install both holds before dropping either reservation.
    if failed, move.protectCleanup, moving[move.source] === move, moving[move.target] === move {
      refuseCleanup(move.source)
      refuseCleanup(move.target)
    }
    if moving[move.source] === move { moving[move.source] = nil }
    if moving[move.target] === move { moving[move.target] = nil }
  }

  func finishMove(_ move: Move, now: ContinuousClock.Instant = .now) throws {
    let target = move.target
    let source = move.source
    guard moving[source] === move, moving[target] === move else { throw changed }
    let landed = move.verified
    guard move.file == nil || landed != nil else {
      cancelMove(move, failed: true)
      throw changed
    }
    defer { cancelMove(move) }
    if let file = move.file {
      // A late flush under the old name must not take over a peer's
      // newly-created file. A verified fresh creation can replace this.
      remember(source, file: file, closed: true, failed: true, now: now)
    }
    let open = items.removeValue(forKey: source)
    if var lock = open, lock.expires > now {
      lock.file = landed
      items[target] = lock
    } else if let landed {
      remember(target, file: landed, closed: true, now: now)
    }
  }

  private struct Lock {
    let token: String
    var expires: ContinuousClock.Instant
    var file: File?
    var request: UUID?
    var failed: Bool = false
  }
  private struct Recent {
    let file: File
    let expires: ContinuousClock.Instant
    let closed: Bool
    let failed: Bool
  }
  private var items = [String: Lock]()
  private static let capacity = 512
  // Rotate in batches. A large copy must not scan the whole history
  // for every PUT. Locked files always live in items independently.
  private var recent = [String: Recent]()
  private var older = [String: Recent]()
  private var displaced = [Int: ContinuousClock.Instant]()
  private var overflow = FinderLockHistory()

  private var blocked: Failure { Failure(L("Bloqueado."), 423) }
  private var changed: Failure { Failure(L("O destino mudou durante o envio."), 412) }

  func check(_ path: String, _ header: String?, now: ContinuousClock.Instant = .now) throws {
    guard moving[path] == nil else { throw blocked }
    if let lock = items[path], lock.expires > now, header?.contains(lock.token) != true {
      throw blocked
    }
  }

  private func previous(_ path: String, now: ContinuousClock.Instant) throws -> Recent? {
    if let record = recent[path] ?? older[path] {
      if record.expires > now { return record }
      recent[path] = nil
      older[path] = nil
    }
    // A missing witness after a busy batch is not permission to use
    // the latest server version. A hash collision can only refuse a
    // mutation. No names, timers or disk I/O for overflow records.
    let key = path.hashValue
    if (displaced[key] ?? now) > now || overflow.contains(key, at: now) {
      throw changed
    }
    return nil
  }

  /// An unbound PUT can have a valid local journal but no lock to mark
  /// failed. In that case protect the path without inventing a file version.
  func refuseCleanup(_ path: String, now: ContinuousClock.Instant = .now) {
    if var lock = items[path], lock.expires > now {
      lock.failed = true
      items[path] = lock
      // A competing LOCK may still be waiting for its original file
      // or expire without UNLOCK. Keep the independent hold until a
      // verified write or a fresh creation supersedes this observation.
    }
    if let record = recent[path] ?? older[path] {
      remember(path, file: record.file, closed: true, failed: true, now: now)
    } else {
      makeRoom(for: 1, now: now)
      displaced[path.hashValue] = now + .seconds(600)
    }
  }

  private func makeRoom(for count: Int, now: ContinuousClock.Instant) {
    if displaced.count + count > 4096 {
      overflow.retain(displaced, now: now)
      displaced.removeAll(keepingCapacity: true)
    }
  }

  private func remember(
    _ path: String, file: File, closed: Bool, failed: Bool = false, now: ContinuousClock.Instant
  ) {
    if recent.count >= Self.capacity / 2, recent[path] == nil {
      makeRoom(for: older.count, now: now)
      for (name, record) in older where record.expires > now {
        let key = name.hashValue
        displaced[key] = max(displaced[key] ?? now, record.expires)
      }
      swap(&older, &recent)
      recent.removeAll(keepingCapacity: true)
    }
    older[path] = nil
    recent[path] = Recent(file: file, expires: now + .seconds(600), closed: closed, failed: failed)
  }

  func mutation(_ path: String, _ header: String?, now: ContinuousClock.Instant = .now) throws
    -> File?
  {
    try check(path, header, now: now)
    if let item = items[path], item.expires > now {
      guard item.request == nil, !item.failed else { throw blocked }
      if let file = item.file { return file }
    }
    // An automatic cleanup after a failed PUT must not remove even
    // the unchanged original. A later verified save clears this hold.
    let record = try previous(path, now: now)
    guard record?.failed != true else { throw changed }
    return record?.file
  }

  /// A protected volume refuses to delete a just-created empty reservation.
  /// Finder can continue by filling that same file. Treat the next locked
  /// save as a first write, not a replacement of a user document.
  func resumeAfterRefusal(
    _ path: String, file: File, checkpoints: FinderCheckpoints? = nil,
    now: ContinuousClock.Instant = .now
  ) -> Bool {
    guard !file.initial, !file.transient, file.entry.size == 0,
      let start = file.reservedAt, start <= now, now - start < .seconds(60),
      (items[path]?.expires ?? now) <= now, let record = recent[path] ?? older[path],
      record.closed, !record.failed, record.file.reservedAt == start,
      record.file.entry == file.entry,
      record.file.session == file.session, record.file.digest == file.digest,
      record.file.path.utf8.elementsEqual(file.path.utf8),
      record.expires > now + .seconds(540),
      now - start < .seconds(10)
        || checkpoints?.copyingSibling(
          of: file.path, session: file.session, since: start, now: now) == true
    else { return false }
    let resumed = File(
      path: file.path, entry: file.entry, digest: file.digest,
      session: file.session, initial: true, origin: .created)
    remember(path, file: resumed, closed: false, now: now)
    return true
  }

  func removed(_ path: String, previous file: File?) {
    guard let file, let record = recent[path] ?? older[path], record.file.entry == file.entry,
      record.file.path.utf8.elementsEqual(file.path.utf8),
      record.file.session == file.session, record.file.digest == file.digest
    else { return }
    recent[path] = nil
    older[path] = nil
  }

  func acquire(_ path: String, _ header: String?, native: Bool, now: ContinuousClock.Instant = .now)
    throws -> (token: String, expected: File?)
  {
    guard moving[path] == nil else { throw blocked }
    if var current = items[path], current.expires > now {
      guard header?.contains(current.token) == true else { throw blocked }
      current.expires = now + .seconds(600)
      items[path] = current
      return (current.token, nil)
    }
    if native && header != nil { throw changed }
    if items.count >= Self.capacity {
      items = items.filter { $0.value.expires > now }
    }
    let token = "opaquelocktoken:" + UUID().uuidString
    let record = try previous(path, now: now)
    var file = record?.closed == true ? record?.file.reopened : record?.file
    if native, let original = file, record?.failed == false, original.initial,
      !original.transient, original.origin == .created, original.entry.size == 0,
      original.reservedAt != nil, original.document == nil
    {
      file?.emptyDocument = FinderDocumentSave.destination(original.path)
    }
    items[path] = Lock(
      token: token, expires: now + .seconds(600), file: file, failed: record?.failed == true)
    return (token, file)
  }

  func pin(_ path: String, token: String, original: File) throws {
    guard moving[path] == nil, var lock = items[path], lock.token == token, lock.file == nil,
      lock.expires > .now, lock.request == nil, original.path == path, !original.initial
    else { throw changed }
    lock.file = original
    items[path] = lock
  }

  func release(
    _ path: String, _ header: String?, failed: Bool = false, now: ContinuousClock.Instant = .now
  ) throws {
    guard moving[path] == nil, let lock = items[path], header?.contains(lock.token) == true else {
      throw blocked
    }
    items[path] = nil
    if let file = lock.file {
      remember(
        path, file: file, closed: true, failed: failed || lock.failed || lock.request != nil,
        now: now)
    }
  }

  func closedAfterWrite(_ path: String, file: File, now: ContinuousClock.Instant = .now) throws {
    guard !file.initial, !file.transient, file.path == path, file.digest != nil,
      !file.entry.directory, moving[path] == nil, (items[path]?.expires ?? now) <= now
    else { throw changed }
    var written = file
    written.origin = .written
    remember(path, file: written, closed: true, now: now)
  }

  func remember(_ path: String, creation: File, now: ContinuousClock.Instant = .now) throws {
    guard moving[path] == nil, creation.initial, !creation.entry.directory,
      creation.entry.size == 0,
      (items[path]?.expires ?? now) <= now
    else { throw changed }
    var initial = creation
    initial.origin = .created
    if !creation.transient { initial.reservedAt = now }
    remember(path, file: initial, closed: false, now: now)
  }

  func begin(
    _ path: String, _ header: String?, native: Bool, request: UUID,
    allowFinalFlush: Bool = false, now: ContinuousClock.Instant = .now
  ) throws -> Update? {
    guard moving[path] == nil else { throw blocked }
    guard var lock = items[path], lock.expires > now else {
      guard !native || header == nil else { throw changed }
      // WebDAVFS sometimes sends one more nonempty PUT without an If
      // after UNLOCK. Pin our previous observation for the entire request
      // instead of adopting whatever version another Mac just published.
      guard native, allowFinalFlush, let record = try previous(path, now: now) else { return nil }
      guard record.closed, !record.failed else { throw changed }
      let token = "opaquelocktoken:" + UUID().uuidString
      let file = record.file.reopened
      items[path] = Lock(
        token: token, expires: now + .seconds(600), file: file, request: request)
      return Update(token: token, file: file, request: request, afterUnlock: true)
    }
    guard header?.contains(lock.token) == true else { throw blocked }
    guard let file = lock.file else {
      guard !native else { throw changed }
      return nil
    }
    guard lock.request == nil else { throw changed }
    lock.request = request
    items[path] = lock
    return Update(token: lock.token, file: file, request: request)
  }

  func confirm(_ path: String, update: Update, result: File) throws {
    guard var lock = items[path], lock.token == update.token, lock.request == update.request,
      lock.expires > .now, !result.initial, result.session == update.file.session,
      result.path.utf8.elementsEqual(update.file.path.utf8)
    else { throw changed }
    var result = result
    result.origin = update.file.origin == .created ? .created : .written
    if update.afterUnlock {
      items[path] = nil
      remember(path, file: result, closed: true, now: .now)
      return
    }
    lock.file = result
    lock.request = nil
    lock.failed = false
    items[path] = lock
  }
}
