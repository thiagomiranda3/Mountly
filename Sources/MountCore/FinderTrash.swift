import CryptoKit
import Foundation

/// A DELETE without If-Match can only consume a recent version actually
/// presented by this bridge. Store no file names. A miss, a new network
/// session or a stale entry requires a fresh review, never a blind delete.
final class FinderVersions: @unchecked Sendable {
  private struct Witness {
    let tag: String
    let session: UInt64
    let seen: ContinuousClock.Instant
  }
  private let lock = NSLock()
  private var seen = [SHA256.Digest: Witness]()
  private var proofs = FinderReadProofs()

  struct Selection {
    let tag: String
    let delivery: FinderDelivery?
  }

  func beginRead(_ path: String, _ entry: Entry, range: Range<Int64>, session: UInt64)
    -> FinderReadProofs.Reader?
  {
    let key = SHA256.hash(data: Data(path.utf8))
    return lock.withLock {
      proofs.begin(key, entry: entry, range: range, session: session, at: .now)
    }
  }

  func endRead(_ reader: FinderReadProofs.Reader, success: Bool) {
    lock.withLock { proofs.end(reader, success: success, at: .now) }
  }

  static var changed: Failure {
    Failure(
      L(
        "O conteúdo mudou desde a leitura do Finder. O arquivo continua na origem. Confira a versão no painel Arquivos."
      ), 412)
  }

  static var missing: Failure {
    Failure(L("Confirme a versão no painel Arquivos antes de mover para a lixeira."), 412)
  }

  func observe(
    _ path: String, _ entry: Entry, session: UInt64, at now: ContinuousClock.Instant = .now
  ) {
    guard !path.isEmpty else { return }
    let key = SHA256.hash(data: Data(path.utf8))
    lock.withLock {
      guard !entry.directory, entry.versioned, entry.etag.utf8.count <= 256 else {
        seen[key] = nil
        return
      }
      if seen.count >= FinderReadProofs.capacity && seen[key] == nil {
        seen.removeAll(keepingCapacity: true)
      }
      seen[key] = Witness(tag: entry.etag, session: session, seen: now)
    }
  }

  func take(
    _ path: String, ifMatch: String?, session: UInt64,
    at now: ContinuousClock.Instant = .now
  ) throws -> Selection {
    let key = SHA256.hash(data: Data(path.utf8))
    return try lock.withLock {
      let witness = seen.removeValue(forKey: key)
      let tag: String
      if let ifMatch, ifMatch != "*" {
        guard Entry(name: "", etag: ifMatch).versioned else { throw Self.missing }
        if let witness, !witness.tag.utf8.elementsEqual(ifMatch.utf8) { throw Self.missing }
        tag = ifMatch
      } else {
        guard let witness, witness.session == session,
          witness.seen.duration(to: now) < .seconds(120)
        else { throw Self.missing }
        tag = witness.tag
      }
      return Selection(
        tag: tag, delivery: try proofs.expected(key, tag: tag, session: session, at: now))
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
    _ path: String, ifMatch: String?, versions: FinderVersions?, conditions: HTTPConditions? = nil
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
    let selection = try versions.take(path, ifMatch: ifMatch, session: token)
    let tag = selection.tag
    refresh()
    let entry = try await stat(path)
    try conditions?.require(entry)
    guard !entry.directory, entry.versioned, entry.etag.utf8.elementsEqual(tag.utf8)
    else { throw FinderVersions.missing }
    try checkSession(token)
    let action: Change
    if profile.kind == .s3 {
      let info = try await objectInfo(path, entry: entry)
      action = .recycleS3(dest, info)
    } else {
      action = .trashDAV(dest, entry, restoring: false, delivered: selection.delivery)
    }
    try await apply(action, to: path, ifMatch: tag, conditions: conditions, session: token)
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
    guard p.kind == .dav, !entry.directory, entry.versioned, entry.size >= 0 else {
      throw Storage.deleteBlocked
    }
    func lookup(_ name: String) throws -> Entry? {
      guard let last = name.remoteName else { throw Storage.deleteBlocked }
      return try list(parent(name)).first { $0.name.utf8.elementsEqual(last.utf8) }
    }
    let before = try digestDAVFile(
      path, entry: entry, verifying: delivered?.ranges ?? [], check: check)
    if let delivered, delivered.digest != before { throw FinderVersions.changed }
    guard try lookup(path) == entry, try lookup(dest) == nil else { throw FinderVersions.missing }
    try publishDAVFile(
      p.url(path), to: p.url(dest), entry: entry, action: restoring ? .copy : .move, check: check)
    try check()
    guard let saved = try lookup(dest), !saved.directory, saved.versioned,
      saved.size == entry.size, try digestDAVFile(dest, entry: saved, check: check) == before,
      try lookup(dest) == saved, try lookup(path) == (restoring ? entry : nil)
    else { throw Failure(L("Confira os dois nomes no servidor antes de repetir."), 502) }
    try check()
  }
}
