import CryptoKit
import Foundation

/// A DELETE without If-Match can only consume a recent version actually
/// presented by this bridge. Store no file names. A miss, a new network
/// session or a stale entry requires a fresh review, never a blind delete.
final class FinderVersions: @unchecked Sendable {
  fileprivate struct Metadata: Equatable {
    let size: Int64
    let modified: Date

    init(_ entry: Entry) {
      size = entry.size
      modified = entry.modified
    }
  }

  private struct Witness {
    let metadata: Metadata
    let tag: String
    let session: UInt64
    let seen: ContinuousClock.Instant?
  }
  private let lock = NSLock()
  private var seen = [SHA256.Digest: Witness]()
  // PROPFIND and HEAD can run while Finder's Replace sheet is open.
  // If a previous listing changed, was consumed or no longer fits, a
  // later listing alone cannot authorize an unconditional DELETE. A
  // false positive only asks for a verified read or explicit condition.
  private var review = FinderPathHistory()
  private var proofs = FinderReadProofs()
  private let webDAV: Bool
  private let editing: Bool
  private let protectsDeletes: Bool

  init(webDAV: Bool = false, editing: Bool = false, protectsDeletes: Bool = true) {
    self.protectsDeletes = protectsDeletes
    self.webDAV = webDAV
    self.editing = editing
  }

  static var documentChanged: Failure {
    Failure(
      L(
        "O documento mudou ou a leitura está incompleta. Confira a versão no servidor e salve a edição com outro nome."
      ),
      412)
  }

  func archiveRead(_ path: String, file: FinderLocks.File) -> FinderReadProofs.ArchiveRead? {
    let key = contentKey(path)
    return lock.withLock { proofs.archiveRead(key, entry: file.entry, session: file.session) }
  }

  func reviewed(_ path: String, entry: Entry?, session: UInt64) throws -> FinderDelivery? {
    let key = contentKey(path)
    return try lock.withLock { try proofs.forSave(key, entry: entry, session: session) }
  }

  func advanced(_ path: String, entry: Entry, digest: Data, session: UInt64) {
    let key = contentKey(path)
    lock.withLock {
      proofs.advanced(key, entry: entry, digest: digest, session: session, at: .now)
      // A verified PUT may legitimately change our own reservation.
      // Pin its result without claiming Finder saw the new listing.
      if protectsDeletes {
        record(SHA256.hash(data: Data(path.utf8)), entry, session: session, seen: nil)
      }
    }
  }

  // Finder may ask to read the composed spelling and save the decomposed
  // spelling. The entry inside the proof still uses the exact server bytes.
  private func contentKey(_ path: String) -> SHA256.Digest {
    SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
  }

  struct Selection {
    let tag: String
    let delivery: FinderDelivery?
    fileprivate let metadata: Metadata?
    fileprivate let name: String?
    fileprivate let read: FinderReadProofs.Identity?

    func matches(_ entry: Entry, on provider: Provider) -> Bool {
      guard !entry.directory, entry.etag.utf8.elementsEqual(tag.utf8) else { return false }
      // A later folder refresh can replace the listing witness, never
      // the size, remote spelling or timestamp of an actual GET.
      if delivery != nil {
        guard read == FinderReadProofs.Identity(entry) else { return false }
      } else if let metadata {
        guard metadata == Metadata(entry), name?.utf8.elementsEqual(entry.name.utf8) == true
        else { return false }
      }
      if entry.versioned { return true }
      return provider == .dav && entry.canCheckDAVRetention && metadata == Metadata(entry)
    }
  }

  func beginRead(_ path: String, _ entry: Entry, range: Range<Int64>, session: UInt64)
    -> FinderReadProofs.Reader?
  {
    let key = contentKey(path)
    return lock.withLock {
      proofs.begin(
        key, entry: entry, range: range, session: session, at: .now, webDAV: webDAV,
        editing: editing)
    }
  }

  func endRead(_ reader: FinderReadProofs.Reader, success: Bool) {
    lock.withLock { proofs.end(reader, success: success, at: .now) }
  }

  static var changed: Failure {
    Failure(
      finderReview: L(
        "O conteúdo mudou desde a leitura do Finder. O arquivo continua na origem. Confira a versão no painel Arquivos."
      ))
  }

  static var missing: Failure {
    Failure(finderReview: L("Confirme a versão no painel Arquivos antes de mover para a lixeira."))
  }

  func observe(
    _ path: String, _ entry: Entry, session: UInt64, at now: ContinuousClock.Instant = .now
  ) {
    guard !path.isEmpty else { return }
    let key = SHA256.hash(data: Data(path.utf8))
    lock.withLock { record(key, entry, session: session, seen: now) }
  }

  // Seeing the same large folder repeatedly must not grow the filter.
  private func requireReview(_ key: SHA256.Digest) {
    if !review.contains(key) { review.add(key) }
  }

  private func record(
    _ key: SHA256.Digest, _ entry: Entry, session: UInt64, seen now: ContinuousClock.Instant?
  ) {
    let eligible =
      !entry.directory && entry.etag.utf8.count <= 256
      && (entry.versioned || (webDAV && entry.canCheckDAVRetention))
    guard eligible else {
      if seen.removeValue(forKey: key) != nil || !entry.directory { requireReview(key) }
      return
    }
    let metadata = Metadata(entry)
    if let previous = seen[key] {
      if previous.session != session
        || (now != nil
          && (previous.metadata != metadata
            || !previous.tag.utf8.elementsEqual(entry.etag.utf8)))
      {
        requireReview(key)
      }
    } else if seen.count >= FinderReadProofs.capacity {
      for discarded in seen.keys { requireReview(discarded) }
      seen.removeAll(keepingCapacity: true)
    }
    seen[key] = Witness(metadata: metadata, tag: entry.etag, session: session, seen: now)
  }

  func take(
    _ path: String, ifMatch: String?, session: UInt64,
    at now: ContinuousClock.Instant = .now, protectedS3: Bool = false
  ) throws -> Selection {
    let key = SHA256.hash(data: Data(path.utf8))
    let content = contentKey(path)
    return try lock.withLock {
      let witness = seen.removeValue(forKey: key)
      // A stale conditional request can fail after take returns. Its
      // retry cannot just acquire a new listing for a different revision.
      defer { requireReview(key) }
      let tag: String
      if let ifMatch, ifMatch != "*" {
        guard Entry(name: "", etag: ifMatch).versioned else { throw Self.missing }
        if let witness, !witness.tag.utf8.elementsEqual(ifMatch.utf8) { throw Self.missing }
        tag = ifMatch
      } else {
        guard let witness, witness.session == session, let observed = witness.seen,
          observed <= now, observed.duration(to: now) < .seconds(120)
        else { throw Self.missing }
        tag = witness.tag
      }
      let delivery = try proofs.expected(
        content, tag: tag, session: session, at: now,
        protectedS3: protectedS3 && !webDAV && editing)
      // A listing token is a candidate, never a precondition by itself.
      // A partial or conflicting read throws above. Only an unread file
      // may use the independent HEAD + GET path on the transport queue.
      if delivery == nil, (ifMatch == nil || ifMatch == "*"), review.contains(key) {
        throw Self.missing
      }
      return Selection(
        tag: tag, delivery: delivery, metadata: witness?.metadata, name: path.remoteName,
        read: delivery == nil ? nil : proofs.identity(content))
    }
  }
}

extension Storage {
  static var deleteBlocked: Failure {
    Failure(L("A proteção desta conexão bloqueou a exclusão pelo Finder."), 403)
  }

  /// Retain files indefinitely. No background sweeps and no downgrade to
  /// ordinary DELETE if a provider rejects retention or loses the reply.
  func deleteFromFinder(
    _ path: String, ifMatch: String?, versions: FinderVersions?, conditions: HTTPConditions? = nil,
    webDAVFS: Bool = false
  ) async throws
    -> String?
  {
    let token = sessionGeneration
    guard profile.protectFinderDeletes == true else {
      try await apply(.delete, to: path, ifMatch: ifMatch, conditions: conditions, session: token)
      return nil
    }
    guard profile.kind.web, !profile.usesLocalDisk, let versions,
      let dest = S3Trash.destination(path)
    else { throw Self.deleteBlocked }
    let selection = try versions.take(
      path, ifMatch: ifMatch, session: token, protectedS3: webDAVFS && profile.kind == .s3)
    let tag = selection.tag
    refresh()
    let entry = try await stat(path)
    // This is a local comparison before any storage mutation. Never
    // classify a 412 received during apply as a known refusal.
    do {
      try conditions?.require(entry)
    } catch let failure as Failure where failure.status == 412 {
      throw FinderVersions.missing
    }
    guard selection.matches(entry, on: profile.kind) else { throw FinderVersions.missing }
    try checkSession(token)
    let action: Change
    if profile.kind == .s3 {
      let info = try await objectInfo(path, entry: entry)
      action = .recycleS3(dest, info, delivered: selection.delivery)
    } else {
      action = .trashDAV(dest, entry, restoring: false, delivered: selection.delivery)
    }
    // The storage writer rechecks the exact reviewed entry. An unquoted
    // token isn't an HTTP precondition. Keep all caller conditions intact.
    try await apply(
      action, to: path, ifMatch: entry.versioned ? tag : nil, conditions: conditions, session: token
    )
    return dest
  }
}

extension Remote {
  /// WebDAV MOVE has one conditional request. A restore uses COPY so the
  /// retained object remains present. On an uncertain result leave both
  /// names for manual inspection and never replay or issue a separate DELETE.
  func trashDAV(
    _ path: String, to dest: String, entry: Entry, restoring: Bool, delivered: FinderDelivery?,
    check: () throws -> Void
  ) throws {
    guard p.kind == .dav, let probe = entry.davRetentionProbe else {
      throw Storage.deleteBlocked
    }
    func lookup(_ name: String) throws -> Entry? {
      guard let last = name.remoteName else { throw Storage.deleteBlocked }
      return try list(parent(name)).first { $0.name.utf8.elementsEqual(last.utf8) }
    }
    // The Finder need not open a destination before replacing it. If
    // there is no byte receipt and PROPFIND omitted quotes, first require
    // an independent strong HEAD response with the reviewed size. Never
    // switch to this path after a partial read or a failed comparison.
    if !entry.versioned && !restoring && delivered == nil {
      try check()
      try call(
        p.url(path), method: "HEAD", headers: ["If-Match: " + probe.etag],
        fullSize: entry.size, version: probe.etag, expectedResponse: .davIdentity)
    }
    // Require the exact strong ETag on the GET response, even for an
    // empty file. The GET and the MOVE/COPY share the same If-Match.
    let before = try digestDAVFile(
      path, entry: probe, verifying: delivered?.ranges ?? [], check: check)
    if let delivered, delivered.digest != before { throw FinderVersions.changed }
    guard try lookup(path) == entry, try lookup(dest) == nil else { throw FinderVersions.missing }
    try publishDAVFile(
      p.url(path), to: p.url(dest), entry: probe, action: restoring ? .copy : .move, check: check)
    try check()
    guard let saved = try lookup(dest), let savedProbe = saved.davRetentionProbe,
      saved.size == entry.size, try digestDAVFile(dest, entry: savedProbe, check: check) == before,
      try lookup(dest) == saved, try lookup(path) == (restoring ? entry : nil)
    else { throw Failure(L("Confira os dois nomes no servidor antes de repetir."), 502) }
    try check()
  }
}
