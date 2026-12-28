import CMount
import CryptoKit
import Foundation

extension Profile {
  // Bind the exact UTF-8 bytes, including the path in the journal. Two S3
  // keys may compare equal as Swift strings while having different bytes.
  func recoveryTarget(_ path: String) -> String {
    let fields = [
      id.uuidString, kind.rawValue, endpoint, String(port), user, root, bucket, region,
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
  package init(profile: Profile, path: String, size: Int64?, version: String, base: URL = root)
    throws
  {
    let fm = FileManager.default
    folder = base.appendingPathComponent(profile.id.uuidString).appendingPathComponent(
      UUID().uuidString)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    file = folder.appendingPathComponent("upload.data")
    do {
      let free =
        try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        ?? 0
      guard free > 64 << 20, (size ?? 0) < Int64(free) - (64 << 20) else {
        throw Failure(L("Espaço insuficiente no Mac."), 507)
      }
      try update(
        "INSERT INTO upload VALUES(1,?1,?2,?3,?4,NULL)",
        ["receiving", path, version, profile.recoveryTarget(path)])
      guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
      else { throw Failure(L("Falha ao reservar espaço."), 507) }
    } catch {
      try? fm.removeItem(at: folder)
      throw error
    }
  }
  // Keep "receiving" until the staged bytes and their digest are both durable.
  func beginUpload(_ digest: Data) throws {
    try update(
      "UPDATE upload SET state=?1, content=?2 WHERE id=1 AND state='receiving'",
      ["uploading", digest.base64EncodedString()])
  }
  package func record(_ state: String) throws {
    try update("UPDATE upload SET state=?1 WHERE id=1", [state])
  }

  private func update(_ sql: String, _ values: [String]) throws {
    var db: OpaquePointer?
    var statement: OpaquePointer?
    defer {
      sqlite3_finalize(statement)
      sqlite3_close(db)
    }
    let failure = Failure(L("Não foi possível atualizar o diário de recuperação."), 507)
    guard sqlite3_open(folder.appendingPathComponent("journal.sqlite").path, &db) == SQLITE_OK,
      sqlite3_exec(
        db,
        "PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS upload (id INTEGER PRIMARY KEY, state TEXT, path TEXT, version TEXT, target TEXT, content TEXT)",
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
    try FileManager.default.removeItem(at: folder)
  }
  package static func pending(_ id: UUID) -> [URL] {
    (try? FileManager.default.contentsOfDirectory(
      at: root.appendingPathComponent(id.uuidString), includingPropertiesForKeys: nil,
      options: .skipsHiddenFiles)) ?? []
  }
}

package struct PendingUpload: Sendable, Identifiable, Equatable {
  private let target: String?
  private let content: Data?
  package let id: URL
  package let path: String
  package let state: String
  package let version: String
  package var file: URL { id.appendingPathComponent("upload.data") }
  package var description: String {
    switch state {
    case "receiving": L("Parcial · envio interrompido")
    case "conflict": L("Conflito com a versão remota")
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
    guard
      sqlite3_open_v2(
        folder.appendingPathComponent("journal.sqlite").path, &db, SQLITE_OPEN_READONLY, nil)
        == SQLITE_OK,
      sqlite3_prepare_v2(db, "SELECT * FROM upload WHERE id=1", -1, &stmt, nil)
        == SQLITE_OK,
      sqlite3_step(stmt) == SQLITE_ROW, let p = sqlite3_column_text(stmt, 2),
      let s = sqlite3_column_text(stmt, 1), let v = sqlite3_column_text(stmt, 3)
    else { throw Failure(L("Registro incompleto.")) }
    path = String(cString: p)
    state = String(cString: s)
    version = String(cString: v)
    // The four-column format predates destination binding. Keep local export
    // available without retroactively trusting the current profile.
    if sqlite3_column_count(stmt) == 6, let t = sqlite3_column_text(stmt, 4),
      let c = sqlite3_column_text(stmt, 5)
    {
      target = String(cString: t)
      content = Data(base64Encoded: String(cString: c))
    } else {
      target = nil
      content = nil
    }
  }
  package func export(to url: URL) throws {
    guard !FileManager.default.fileExists(atPath: url.path) else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    try FileManager.default.copyItem(at: file, to: url)
  }
}

extension PendingUpload {
  package var needsReview: Bool { ["conflict", "unconfirmed", "uploading"].contains(state) }
  package var canRecover: Bool { needsReview && target != nil && content?.count == 32 }
  package func matches(_ profile: Profile) -> Bool {
    canRecover && profile.canWrite && target == profile.recoveryTarget(path)
      && id.deletingLastPathComponent().lastPathComponent == profile.id.uuidString
  }
  @concurrent package func recover(using storage: Storage) async throws -> String {
    guard matches(storage.profile), let content, try PendingUpload(folder: id) == self,
      try pathParts(path).joined(separator: "/") == path, !path.isEmpty,
      try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile
        == true,
      try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
    else { throw Failure(L("Pendência incompatível.")) }
    let token = storage.sessionGeneration
    guard try fileDigest(file) == content else {
      throw Failure(L("O conteúdo da pendência mudou. Use a exportação local para revisar."), 412)
    }
    let ext = (path as NSString).pathExtension
    let copy = parent(path).appendingRemote(
      "Mountly-recovered-" + UUID().uuidString
        + (ext.isEmpty || ext.utf8.count > 32 ? "" : "." + ext))
    try await storage.apply(.put(file, nil), to: copy, expected: content, session: token)
    return copy
  }
}
