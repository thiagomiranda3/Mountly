import CMount
import CryptoKit
import Foundation

extension Profile {
  // Bind the exact UTF-8 bytes, including the path in the journal. Two S3
  // keys may compare equal as Swift strings while having different bytes.
  func recoveryTarget(_ path: String) -> String {
    let fields = [
      id.uuidString, kind.rawValue, endpoint, String(port), destinationUser, root, bucket, region,
      allowPlain ? "plain" : "secure", path,
    ]
    return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8))).base64EncodedString()
  }
}

/// One private folder per upload. A crash never makes the staged file disposable cache.
package struct Journal: Sendable {
  package static let root: URL = {
    #if DEBUG || MOUNTLY_BENCH
      if CommandLine.arguments.contains("--smoke-test") {
        return EditSession.root.appendingPathComponent("TestPending")
      }
    #endif
    return URL.applicationSupportDirectory.appendingPathComponent("Mountly/Pending")
  }()
  package let folder: URL, file: URL
  let files: JournalFiles
  let expectedBytes: Int64?
  let destination: String
  // A stopped or sleeping process still owns this advisory lock.
  private let writer: ClaimWitness?
  private let localWriter: ExclusiveLease
  fileprivate static func seal(
    _ folder: URL, state: String, path: String, version: String, target: String, content: String
  ) -> String {
    let fields = [
      folder.deletingLastPathComponent().lastPathComponent, folder.lastPathComponent,
      state, path, version, target, content,
    ]
    return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8))).base64EncodedString()
  }
  package init(profile: Profile, path: String, size: Int64?, version: String, base: URL = root)
    throws
  {
    guard (size ?? 0) >= 0 else { throw Failure(L("Requisição inválida."), 400) }
    expectedBytes = size
    destination = profile.recoveryTarget(path)
    let fm = FileManager.default
    folder = base.appendingPathComponent(profile.id.uuidString).appendingPathComponent(
      UUID().uuidString)
    try Self.prepareDirectory(for: profile.id, base: base)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    file = folder.appendingPathComponent("upload.data")
    files = try JournalFiles(folder)
    do {
      localWriter = try Self.lease(folder)
      let free =
        try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        ?? 0
      guard free > StagingSpace.margin, (size ?? 0) < Int64(free - StagingSpace.margin) else {
        throw StagingSpace.full
      }
      writer = profile.kind.usesRename ? try ClaimWitness(folder: folder, create: true) : nil
      if writer != nil { try files.remember("writer.lock") }
      try files.create("journal.sqlite")
      try files.create("upload.data")
      let target = destination
      let proof = Self.seal(
        folder, state: "receiving", path: path, version: version, target: target, content: "")
      try update(
        "INSERT INTO upload VALUES(1,?1,?2,?3,?4,NULL,?5)",
        ["receiving", path, version, target, proof])
    } catch {
      files.removeIfUnchanged(payload: nil)
      throw error
    }
  }
  // Keep "receiving" until the staged bytes and their digest are both durable.
  func beginUpload(_ digest: Data) throws {
    guard digest.count == 32 else { throw Failure(L("Registro incompleto.")) }
    try transition("uploading", digest: digest)
  }
  // A MOVE receipt authorizes local export only. Persist the destination
  // with the state so the existing seal covers both raw paths. An older
  // client also cannot treat this state as a retryable upload.
  func retainMove(to destination: String, digest: Data) throws {
    guard digest.count == 32, !destination.isEmpty,
      try pathParts(destination).joined(separator: "/").utf8.elementsEqual(destination.utf8)
    else { throw Failure(L("Registro incompleto.")) }
    try transition(PendingUpload.movePrefix + destination, digest: digest)
  }

  /// This local copy belongs to a completed native PUT whose final MOVE
  /// is still outstanding. Keep both names sealed. It is for export only,
  /// never for retrying the replacement or releasing a different claim.
  func awaitDocument(_ target: String, digest: Data) throws {
    let record = try PendingUpload(folder: folder)
    guard record.state == "uploading", record.sealedUpload == digest,
      !target.isEmpty, try pathParts(target).joined(separator: "/").utf8.elementsEqual(target.utf8),
      FinderDocumentSave.destination(record.path)?.utf8.elementsEqual(target.utf8) == true
        || FinderPackageSave.proposedMember(record.path)?.utf8.elementsEqual(target.utf8) == true
    else { throw FinderVersions.documentChanged }
    try files.requireVerified(file, digest: digest)
    try files.requireOriginal("payload.plist")
    try transition(PendingUpload.documentPrefix + target, digest: nil)
  }

  /// No server action, and no second journal write on successful saves.
  /// Mark the attributes first. A crash between transactions must leave the
  /// main entry recoverable on its own, with no promise of a complete set.
  func pairDocument(with attributes: Journal, for profile: Profile) throws {
    func documentRecord(_ journal: Journal) throws -> PendingUpload {
      let record = try PendingUpload(folder: journal.folder)
      guard record.state.hasPrefix(PendingUpload.documentPrefix),
        record.id.deletingLastPathComponent().lastPathComponent == profile.id.uuidString,
        record.target == journal.destination, journal.destination == profile.recoveryTarget(record.path),
        let bytes = record.sealedUpload
      else { throw FinderDocumentReceipt.invalid }
      try journal.files.requireVerified(journal.file, digest: bytes)
      try journal.files.requireOriginal("payload.plist")
      return record
    }
    let first = try documentRecord(self)
    let second = try documentRecord(attributes)
    let receipt = try FinderDocumentReceipt(document: first, attributes: second)
    try FinderDocumentReceipt.requireAppleDouble(attributes.file)
    try attributes.transition(receipt.state, digest: nil, matching: second)
    try transition(receipt.state, digest: nil, matching: first)
  }

  /// The other members keep their independent export receipts. Bind
  /// this closed set to the text file in one durable SQLite transition.
  func recordPackage(_ receipt: FinderPackageReceipt) throws {
    let record = try PendingUpload(folder: folder)
    guard record.documentDestination != nil, record.path.remoteName == "TXT.rtf",
      !record.state.hasPrefix(FinderPackageReceipt.prefix),
      receipt.identifiers.contains(folder.lastPathComponent)
    else { throw FinderPackageReceipt.invalid }
    try transition(receipt.state, digest: nil)
  }

  func recordFailure(_ error: Error) throws {
    let failure = error as? Failure
    if failure?.lockedBeforeWriting == true {
      try record("editing")
    } else {
      try record(failure?.status == 412 ? "conflict" : "unconfirmed")
    }
  }
  package func record(_ state: String) throws {
    guard ["confirmed", "unconfirmed", "conflict", "editing"].contains(state) else {
      throw Failure(L("Registro incompleto."))
    }
    try transition(state, digest: nil)
  }

  // Refuse to overwrite a damaged row or roll back a newer transition.
  private func transition(
    _ state: String, digest: Data?, matching expected: PendingUpload? = nil
  ) throws {
    let prior = try PendingUpload(folder: folder)
    guard expected == nil || expected == prior,
      let proof = prior.proof, let target = prior.target,
      prior.state != "confirmed", digest == nil || prior.state == "receiving"
    else {
      throw Failure(L("Registro incompleto."))
    }
    if let digest {
      try RecoveryPayload.seal(prior, digest: digest)
      try files.remember("payload.plist")
    }
    let content = (digest ?? prior.content)?.base64EncodedString() ?? ""
    let next = Self.seal(
      folder, state: state, path: prior.path, version: prior.version,
      target: target, content: content)
    try update(
      "UPDATE upload SET state=?1, content=NULLIF(?2,''), proof=?3 WHERE id=1 AND proof=?4",
      [state, content, next, proof])
  }

  private func update(_ sql: String, _ values: [String]) throws {
    try execute(sql, values, at: files.database())
    try files.databaseUpdated()
  }

  private func execute(_ sql: String, _ values: [String], at path: String) throws {
    var db: OpaquePointer?
    var statement: OpaquePointer?
    defer {
      sqlite3_finalize(statement)
      sqlite3_close(db)
    }
    let failure = Failure(L("Não foi possível atualizar o diário de recuperação."), 507)
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
      sqlite3_exec(
        db,
        "PRAGMA fullfsync=ON; PRAGMA synchronous=EXTRA; CREATE TABLE IF NOT EXISTS upload (id INTEGER PRIMARY KEY, state TEXT, path TEXT, version TEXT, target TEXT, content TEXT, proof TEXT NOT NULL)",
        nil, nil, nil) == SQLITE_OK
    else { throw failure }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure }
    let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (i, text) in values.enumerated() {
      guard sqlite3_bind_text(statement, Int32(i + 1), text, -1, copy) == SQLITE_OK else {
        throw failure
      }
    }
    guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw failure }
  }
  package func confirmed() throws {
    try record("confirmed")
    let final = try PendingUpload(folder: folder)
    guard final.state == "confirmed" else { throw Failure(L("Registro incompleto.")) }
    guard let digest = final.sealedUpload else { return }
    files.removeIfUnchanged(payload: digest)
  }
}

package struct PendingUpload: Sendable, Identifiable, Equatable {
  fileprivate let target: String?
  fileprivate let content: Data?
  fileprivate let proof: String?
  package let id: URL
  package let path: String
  package let state: String
  package let version: String
  package var file: URL { id.appendingPathComponent("upload.data") }
  fileprivate static let documentPrefix = "document-save/"
  package var documentDestination: String? {
    if FinderDocumentReceipt(self) != nil { return FinderDocumentSave.destination(path) }
    if FinderPackageReceipt(self) != nil { return FinderPackageSave.proposedMember(path) }
    guard state.utf8.starts(with: Self.documentPrefix.utf8), proof != nil, content?.count == 32
    else { return nil }
    let name = String(decoding: state.utf8.dropFirst(Self.documentPrefix.utf8.count), as: UTF8.self)
    guard let parts = try? pathParts(name), !name.isEmpty,
      parts.joined(separator: "/").utf8.elementsEqual(name.utf8),
      FinderDocumentSave.destination(path)?.utf8.elementsEqual(name.utf8) == true
        || FinderPackageSave.proposedMember(path)?.utf8.elementsEqual(name.utf8) == true
    else { return nil }
    return name
  }
  fileprivate static let movePrefix = "s3-move/"
  package var moveDestination: String? {
    guard state.utf8.starts(with: Self.movePrefix.utf8), proof != nil,
      content?.count == 32 else { return nil }
    let value = String(decoding: state.utf8.dropFirst(Self.movePrefix.utf8.count), as: UTF8.self)
    guard !value.isEmpty, let parts = try? pathParts(value),
      parts.joined(separator: "/").utf8.elementsEqual(value.utf8) else { return nil }
    return value
  }
  package var description: String {
    if packageDestination != nil { return L("Pacote RTFD sem confirmação · cópia do editor") }
    if pairedDocument != nil { return L("Documento sem confirmação · com atributos do Mac") }
    if attributesOfDocument != nil { return L("Atributos do Mac · arquivo AppleDouble") }
    if documentDestination != nil { return L("Documento sem confirmação · cópia do editor") }
    if moveDestination != nil { return L("Movimentação no S3 · cópia para conferir") }
    return switch state {
    case "receiving": L("Parcial · envio interrompido")
    case "conflict": L("Conflito com a versão remota")
    case "editing": L("Envio pausado por possível edição simultânea")
    case "confirmed": L("Confirmado · limpeza pendente")
    default: L("Sem confirmação do servidor")
    }
  }
  package init(folder: URL) throws {
    id = folder
    var db: OpaquePointer?
    var stmt: OpaquePointer?
    defer {
      sqlite3_finalize(stmt)
      sqlite3_close(db)
    }
    let incomplete = Failure(L("Registro incompleto."))
    // SQLite NOFOLLOW checks every component. macOS can hand us a temporary
    // directory under /var, which is a symlink to /private/var.
    try Journal.checkDirectory(folder)
    guard let parent = realpath(folder.path, nil) else { throw incomplete }
    defer { free(parent) }
    let database = String(cString: parent) + "/journal.sqlite"
    // A readable old row is not evidence of a completed transaction.
    // Never replay or clean up when SQLite still has private recovery state.
    func quiescent() -> Bool {
      for suffix in ["-journal", "-wal"] {
        var info = stat()
        if lstat(database + suffix, &info) == 0 {
          if info.st_mode & S_IFMT != S_IFREG || info.st_size != 0 { return false }
        } else if errno != ENOENT { return false }
      }
      return true
    }
    guard quiescent(),
      sqlite3_open_v2(
        database, &db,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
        == SQLITE_OK,
      sqlite3_prepare_v2(db, "PRAGMA quick_check(1)", -1, &stmt, nil) == SQLITE_OK,
      sqlite3_step(stmt) == SQLITE_ROW, let result = sqlite3_column_text(stmt, 0),
      String(cString: result) == "ok"
    else { throw incomplete }
    sqlite3_finalize(stmt)
    stmt = nil
    guard sqlite3_prepare_v2(db, "SELECT * FROM upload", -1, &stmt, nil) == SQLITE_OK,
      sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_int64(stmt, 0) == 1
    else { throw incomplete }
    func text(_ index: Int32) throws -> String {
      guard sqlite3_column_type(stmt, index) == SQLITE_TEXT,
        let value = sqlite3_column_text(stmt, index),
        let valid = String(
          validating: UnsafeBufferPointer(
            start: value, count: Int(sqlite3_column_bytes(stmt, index))), as: UTF8.self),
        !valid.utf8.contains(0)
      else { throw incomplete }
      return valid
    }
    state = try text(1)
    path = try text(2)
    version = try text(3)
    let columns = sqlite3_column_count(stmt)
    guard [4, 6, 7].contains(columns) else { throw incomplete }
    if columns >= 6 {
      let destination = try text(4)
      let encoded = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? "" : try text(5)
      target = destination
      content = encoded.isEmpty ? nil : Data(base64Encoded: encoded)
      if columns == 7 {
        let signature = try text(6)
        guard
          signature
            == Journal.seal(
              folder, state: state, path: path, version: version,
              target: destination, content: encoded)
        else { throw incomplete }
        proof = signature
      } else {
        proof = nil
      }
    } else {
      target = nil
      content = nil
      proof = nil
    }
    guard sqlite3_step(stmt) == SQLITE_DONE, quiescent() else { throw incomplete }
  }
  /// Even a damaged or partial upload can contain irreplaceable work. Copy it
  /// faithfully but report whether it matches a confirmed journal digest.
  @discardableResult package func export(to url: URL, in folder: LocalCopyFolder? = nil) throws
    -> Bool
  {
    let initial = try Self.copyPayload(file, to: url, in: folder)
    return proof != nil && content == initial.digest && state != "receiving"
      && (try? PendingUpload(folder: id)) == self
  }

  static func copyPayload(
    _ file: URL, to url: URL, in folder: LocalCopyFolder?,
    validate: (EditSession.InspectedFile) throws -> Void = { _ in }
  ) throws -> EditSession.InspectedFile {
    let target = try ExportFile(url, in: folder)
    let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
    let source = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
    guard parent.path != source.path, parent.path.relativeLocalPath(to: source.path + "/") == nil,
      url.isFileURL
    else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    let initial = try EditSession.InspectedFile(file, metadata: true)
    try validate(initial)
    try target.copy(from: file, digest: initial.digest, metadata: true, inspected: initial) {
      try initial.recheck(file)
      try validate(initial)
    }
    return initial
  }
}

extension PendingUpload {
  func hasVerifiedPayload() throws -> Bool {
    guard canRecover, let content, proof != nil else { return false }
    return try fileDigest(file) == content
  }
  package var possibleEdit: Bool { state == "editing" }
  package var needsReview: Bool {
    possibleEdit || ["conflict", "unconfirmed", "uploading"].contains(state)
  }
  package var canRecover: Bool { needsReview && target != nil && content?.count == 32 }
  func sameTarget(_ profile: Profile) -> Bool {
    canRecover && target == profile.recoveryTarget(path)
      && id.deletingLastPathComponent().lastPathComponent == profile.id.uuidString
  }
  package func matches(_ profile: Profile) -> Bool {
    profile.canWrite && sameTarget(profile)
  }
  @concurrent package func recover(using storage: Storage, approved: Storage.Session) async throws
    -> String
  {
    try storage.checkSession(approved)
    guard matches(storage.profile), let content, try PendingUpload(folder: id) == self,
      try pathParts(path).joined(separator: "/") == path, !path.isEmpty,
      try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile
        == true,
      try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
    else { throw Failure(L("Pendência incompatível.")) }
    // Storage.apply validates the staged bytes before its first remote operation.
    let ext = (path as NSString).pathExtension
    let copy = parent(path).appendingRemote(
      "Mountly-recovered-" + UUID().uuidString
        + (ext.isEmpty || ext.utf8.count > 32 ? "" : "." + ext))
    try await storage.apply(
      .put(file, nil), to: copy, expected: content, session: approved.generation)
    return copy
  }
}

/// Diagnostic names. A name alone never proves ownership. Only a new
/// witnessed claim can be reviewed for release on the original Mac.
package struct WriteLocations: Codable, Sendable {
  fileprivate let target: String
  package let path: String
  let transaction: UUID
  let claim: UUID?
  fileprivate let replacing: Bool
  let witness: ClaimWitness.Identity?
  package let issuer: String?
  // Never delete a displaced file. Keep newly created WebDAVFS
  // placeholders and AppleDouble history hidden like the sidecars.
  enum Companion: String, Codable, Sendable {
    case empty, metadata
  }
  fileprivate let companion: Companion?
  fileprivate let reservationProof: Data?
  package var backup: String? {
    guard replacing else { return nil }
    let name =
      switch companion {
      case .empty: FinderReservations.name(transaction, proof: reservationProof)
      case .metadata: ".Mountly-metadata-" + transaction.uuidString
      case nil: "Mountly-backup-" + transaction.uuidString
      }
    return parent(path).appendingRemote(name)
  }
  package var temporary: String {
    parent(path).appendingRemote("Mountly-upload-" + transaction.uuidString + ".partial")
  }
  package var reservation: String? {
    guard let claim else { return nil }
    return parent(path).appendingRemote(Self.marker(path, claim: claim, issuer: issuer))
  }
  static func marker(_ path: String, claim: UUID, issuer: String?) -> String {
    prefix(path) + (issuer.map { $0 + "-" } ?? "") + claim.uuidString + ".lock"
  }
  static func prefix(_ path: String) -> String {
    let name = path.remoteName ?? ""
    let folded = name.uppercased().precomposedStringWithCanonicalMapping
    let hash = lowerHex(SHA256.hash(data: Data(folded.utf8)))
    return "Mountly-lock-" + hash + "-"
  }
}

extension Journal {
  func saveLocations(
    profile: Profile, path: String, replacing: Bool, content: Data,
    companion: WriteLocations.Companion? = nil
  ) throws
    -> WriteLocations
  {
    let record = try PendingUpload(folder: folder)
    let url = folder.appendingPathComponent("locations.plist")
    guard record.matches(profile), record.state == "uploading", record.content == content,
      record.path.utf8.elementsEqual(path.utf8), let target = record.target,
      !FileManager.default.fileExists(atPath: url.path)
    else { throw Failure(L("Pendência incompatível.")) }
    let transaction = UUID()
    let proof: Data?
    if replacing, companion == .empty {
      let root = folder.deletingLastPathComponent().deletingLastPathComponent()
      proof = FinderReservations(profile: profile, root: root).issue(
        transaction, directory: parent(path))
    } else {
      proof = nil
    }
    let names = WriteLocations(
      target: target, path: path, transaction: transaction,
      claim: profile.kind.usesRename ? UUID() : nil, replacing: replacing,
      witness: writer?.identity, issuer: profile.kind.usesRename ? profile.writerCode : nil,
      companion: replacing ? companion : nil, reservationProof: proof)
    try DiskState.write(names, to: url, durable: true, exclusive: true)
    try files.remember("locations.plist")
    return names
  }
}

extension PendingUpload {
  var sealedUpload: Data? { proof == nil ? nil : content }
  package var locations: WriteLocations? {
    let url = id.appendingPathComponent("locations.plist")
    guard let target, proof != nil,
      let names = try? DiskState.read(WriteLocations.self, from: url, allowLegacy: { _ in false }),
      names.target == target, names.path.utf8.elementsEqual(path.utf8)
    else { return nil }
    return names
  }
}
