import CryptoKit
import Foundation
import Synchronization

/// A native safe save first creates and closes a sibling or writes a file
/// in a newly made AppKit directory. A name alone never authorizes replacing
/// a document. FinderLocks also requires this mount's verified creation.
final class FinderDocumentSave: Sendable {
  let target: String
  private let versions: FinderVersions
  private let previous: FinderLocks.File?
  private let staged: Mutex<Journal?>
  let associated: FinderAtomicCompanion?
  private let pairing = Mutex<FinderAtomicCompanion?>(nil)
  var companion: FinderAtomicCompanion? { pairing.withLock { $0 } }
  var journal: Journal? { staged.withLock { $0 } }

  /// A lock, its recent close and a pending MOVE may all refer to a
  /// stage. Transfer the journal's writer lease to exactly one operation.
  final class Stage: Sendable {
    let proposed: String
    let attempt: String?
    private let held: Mutex<Journal?>
    init(_ journal: Journal, proposed: String, folder: FinderSaveFolder? = nil) {
      self.proposed = proposed
      attempt = folder?.markerName
      held = Mutex(journal)
    }

    func take() -> Journal? {
      held.withLock { value in
        defer { value = nil }
        return value
      }
    }
  }

  init(
    target: String, versions: FinderVersions, previous: FinderLocks.File?, journal: Journal? = nil,
    associated: FinderAtomicCompanion? = nil
  ) {
    self.target = target
    self.versions = versions
    self.previous = previous
    self.associated = associated
    staged = Mutex(journal)
  }

  /// WebDAVFS can issue just PUT(0), LOCK and MOVE when an editor
  /// intentionally clears a document. AppKit can also close the lock
  /// before MOVE. Create a local export only when that actual MOVE is
  /// requested. Most initial zeros are followed by a normal upload.
  static func emptyJournal(
    for file: FinderLocks.File, target: String, profile: Profile, root: URL
  ) throws -> Journal {
    guard file.emptyDocument == target, file.origin == .created, !file.transient,
      !file.entry.directory, file.entry.size == 0, file.reservedAt != nil,
      file.document == nil, let digest = file.digest, digest == Data(SHA256.hash(data: Data())),
      destination(file.path) == target
    else { throw FinderVersions.documentChanged }
    let receipt = try Journal(
      profile: profile, path: file.path, size: 0, version: file.entry.etag, base: root)
    try JournalWriter(receipt).finish()
    guard try receipt.files.verifiedDigest(receipt.file) == digest else {
      throw FinderVersions.documentChanged
    }
    try receipt.beginUpload(digest)
    try receipt.awaitDocument(target, digest: digest)
    return receipt
  }

  /// The lock actor has reserved both names. Keep local I/O outside
  /// that actor and finish sealing the export before any remote change.
  func prepareEmpty(_ file: FinderLocks.File, profile: Profile, root: URL) throws {
    let receipt = try Self.emptyJournal(for: file, target: target, profile: profile, root: root)
    try staged.withLock { current in
      guard current == nil else { throw FinderVersions.documentChanged }
      current = receipt
    }
  }

  /// A syntactic hint for display and for recording the proposed name.
  /// Never grants permission to move, replace or remove anything.
  static func destination(_ source: String) -> String? {
    guard let leaf = source.remoteName else { return nil }
    let directory = parent(source)
    if let folder = directory.remoteName, FinderSaveFolder.recognizes(folder) {
      return parent(directory).appendingRemote(leaf)
    }
    guard let name = atomicName(leaf) else { return nil }
    return directory.appendingRemote(name)
  }

  private static func atomicName(_ leaf: String) -> String? {
    guard leaf.utf8.count > 19, leaf.contains(".sb-"),
      leaf.suffix(19).wholeMatch(of: /\.sb-[A-Fa-f0-9]{8}-[A-Za-z0-9]{6}/) != nil
    else { return nil }
    let name = String(leaf.dropLast(19))
    guard !name.isEmpty, name != ".", name != ".." else { return nil }
    return name
  }

  // Report this refusal as a save, even when a client requests the
  // displacement first and the backend normally tracks MOVE separately.
  struct WouldDisplacePackage: Error {}

  static var packageRefused: Failure {
    Failure(L("Não foi possível salvar o pacote com segurança. Salve uma cópia no Mac antes de fechar o documento."), 403)
  }

  /// When replacing a directory, Foundation first tries to move the
  /// live package to Name.sb-XXXXXXXX-XXXXXX. Do not let an unsupported
  /// second MOVE strand the only copy under that disposable name.
  static func displacesDirectory(_ source: String, to target: String) -> Bool {
    guard parent(source) == parent(target), let name = target.remoteName,
      let original = atomicName(name)
    else { return false }
    return original == source.remoteName
  }

  static func candidate(_ source: String, session: UInt64, folders: FinderCheckpoints) -> String? {
    guard let proposed = destination(source) else { return nil }
    let directory = parent(source)
    guard directory == parent(proposed) || folders.saveFolder(directory, session: session) != nil
    else { return nil }
    return proposed
  }

  static func recognizes(
    _ source: String, to target: String, headers: [String: String],
    session: UInt64, folders: FinderCheckpoints
  ) -> Bool {
    headers["user-agent"]?.hasPrefix("WebDAVFS/") == true
      && (headers["overwrite"] ?? "T") == "T"
      && candidate(source, session: session, folders: folders) == target
  }

  /// Never infer approval from the latest listing. Require the complete
  /// bytes delivered to the editor or a preceding verified publication by
  /// this mounted volume. Reject a missing target if the user had read it.
  func review(_ path: String, current: Entry?, session: UInt64) throws -> FinderDelivery? {
    guard path == target, current?.directory != true else { throw FinderVersions.documentChanged }
    let read = try versions.reviewed(target, entry: current, session: session)
    if let previous {
      guard previous.session == session, !previous.transient, previous.entry == current,
        previous.path.utf8.elementsEqual(path.utf8)
      else { throw FinderVersions.documentChanged }
      if let digest = previous.digest {
        if let read, read.digest != digest { throw FinderVersions.documentChanged }
        if previous.origin != .opened { return read ?? FinderDelivery(digest: digest) }
      }
    }
    if current != nil && read == nil { throw FinderVersions.documentChanged }
    return read
  }

  /// Require the same sealed local bytes received from the Mac. The
  /// previous PUT has not retired its journal. No second staging file or
  /// repeat reservation is needed, even when the network disappears here.
  func requireStage(
    _ source: String, file: FinderLocks.File, as path: String, on remote: Remote
  ) throws {
    guard let journal, path == target, file.origin == .created,
      !file.initial || file.emptyDocument == target,
      file.path.utf8.elementsEqual(source.utf8), let expected = file.digest,
      journal.destination == remote.p.recoveryTarget(source)
    else { throw FinderVersions.documentChanged }
    let record = try PendingUpload(folder: journal.folder)
    guard record.path.utf8.elementsEqual(source.utf8), record.documentDestination == target,
      record.sealedUpload == expected
    else { throw FinderVersions.documentChanged }
    try journal.files.requireVerified(journal.file, digest: expected)
    try journal.files.requireOriginal("journal.sqlite")
    try journal.files.requireOriginal("payload.plist")
  }
}

extension FinderDocumentSave {
  /// A replacement follows the same retained-original path as an ordinary
  /// upload. A failed inspection never removes a name or publishes a body.
  func replace(
    _ source: String, staged: Entry, with content: Data, at path: String, old: Entry,
    sidecar: Entry?, on remote: Remote, using context: (root: URL, session: Storage.ReadSession),
    check: () throws -> Void
  ) throws -> Entry? {
    guard let journal, !staged.directory, !old.directory, let leaf = path.remoteName,
      old.name.utf8.elementsEqual(leaf.utf8),
      let observed = try review(path, current: old, session: context.session.generation)
    else { throw FinderVersions.documentChanged }
    try check()
    if remote.p.kind == .dav {
      _ = try staged.writeValidator(.dav)
      _ = try old.writeValidator(.dav)
      try remote.requireDAVWriteAccess(path, matching: old)
    }
    let editor = EditorSignal(path, profile: remote.p)
    let transaction = UUID().uuidString
    let backup =
      associated?.archive ?? parent(path).appendingRemote("Mountly-backup-" + transaction)
    let original = try remote.publicationDigest(
      path, entry: old, verifying: observed.ranges, reading: context.session, check: check)
    guard original == observed.digest else { throw FinderVersions.documentChanged }
    if let associated {
      // AppKit supplies a second MOVE with the new AppleDouble. Retain
      // the old one next to the matching original under the same UUID.
      let expected = try associated.claim(path)
      guard expected.entry == old, expected.digest == original else {
        throw FinderVersions.documentChanged
      }
    } else if let name = FinderAtomicCompanion.sidecar(path) {
      let witness = try FinderAtomicCompanion.inspect(
        name, entry: sidecar, remote: remote, session: context.session, versions: versions,
        check: check)
      let companion = FinderAtomicCompanion(
        document: path, backup: backup, original: original, published: content, witness: witness)
      pairing.withLock { $0 = companion }
    }
    try journal.files.requireVerified(journal.file, digest: content)
    try journal.files.requireOriginal("journal.sqlite")
    try journal.files.requireOriginal("payload.plist")
    try check()
    return try remote.publishStage(
      source, staged: staged, content: content, to: path, replacing: old, original: original,
      backup: backup, transaction: transaction, editor: editor, moveContext: context, check: check)
  }
}
