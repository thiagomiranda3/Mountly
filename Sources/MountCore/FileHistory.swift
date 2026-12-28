import CMount
import CryptoKit
import Foundation
import Synchronization

/// A bounded, optional activity log. Never used to authorize a retry, a
/// mutation, or the deletion of a journal or a recovery copy.
package final class FileHistory: Sendable {
  package enum Action: String, Codable, CaseIterable, Sendable {
    case upload, download, draft, export, copy, move, trash, delete, directory
  }
  package enum Result: String, Codable, CaseIterable, Sendable {
    case local, confirmed, acknowledged, needsReview, cancelled
  }
  package struct Item: Identifiable, Codable, Sendable {
    package let id: UUID
    package let date: Date
    package let path: String
    package let destination: String?
    package let action: Action
    package let result: Result
    package let version: String?
    package func matches(search: String, action: Action?, result: Result?, since: Date?) -> Bool {
      if let action, self.action != action { return false }
      if let result, self.result != result { return false }
      if let since, date < since { return false }
      return search.isEmpty || path.localizedCaseInsensitiveContains(search)
        || destination?.localizedCaseInsensitiveContains(search) == true
        || version?.localizedCaseInsensitiveContains(search) == true
    }
  }
  static let limit = 512
  static let lifetime: TimeInterval = 30 * 86400
  static let root = Journal.root.deletingLastPathComponent()
    .appendingPathComponent("FileActivity", isDirectory: true)
  private let directory: URL
  private let file: URL
  private let scope: String
  // Separate Storage instances for one connection can race during creation,
  // before SQLite has a file to lock. Bound the number of process locks and
  // take the same stripe for every destination of the same profile.
  private static let gates = (0..<64).map { _ in NSLock() }
  private let incomplete = Mutex(false)
  package let enabled: Bool
  package var missedEvents: Bool { incomplete.withLock { $0 } }
  private static var failure: Failure { Failure(L("Histórico de atividades indisponível.")) }

  init(_ profile: Profile, root: URL = root) {
    enabled = profile.kind != .crypt && profile.recordActivity == true
    scope = profile.recoveryTarget("")
    directory = root
    file = root.appendingPathComponent(profile.id.uuidString + ".sqlite")
  }

  private func transaction<T>(create: Bool, _ operation: (OpaquePointer) throws -> T) throws -> T? {
    let gate = Self.gates[file.lastPathComponent.hashValue & 63]
    gate.lock()
    defer { gate.unlock() }
    if !create && !FileManager.default.fileExists(atPath: file.path) { return nil }
    if create {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    var s = stat()
    guard lstat(directory.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == getuid(),
      s.st_mode & 0o077 == 0
    else { throw Self.failure }
    // Never separately open and close an existing SQLite file. Closing a
    // second descriptor can release another connection's POSIX locks.
    if create && lstat(file.path, &s) != 0 && errno == ENOENT {
      let fd = Darwin.open(file.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
      if fd >= 0 { close(fd) } else if errno != EEXIST { throw Self.failure }
    }
    guard lstat(file.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1,
      s.st_uid == getuid(), s.st_mode & 0o077 == 0
    else { throw Self.failure }
    var connection: OpaquePointer?
    defer { sqlite3_close(connection) }
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
    // Darwin aliases /var to /private/var. Resolve trusted parent aliases
    // only, keeping NOFOLLOW on the final database path.
    guard let parent = realpath(directory.deletingLastPathComponent().path, nil) else {
      throw Self.failure
    }
    defer { free(parent) }
    let canonical =
      String(cString: parent) + "/" + directory.lastPathComponent + "/" + file.lastPathComponent
    guard sqlite3_open_v2(canonical, &connection, flags, nil) == SQLITE_OK,
      let db = connection
    else { throw Self.failure }
    sqlite3_busy_timeout(db, 300)
    sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 65536)
    try Self.exec(
      db,
      """
      PRAGMA trusted_schema=OFF;
      PRAGMA secure_delete=ON;
      PRAGMA synchronous=NORMAL;
      BEGIN IMMEDIATE;
      CREATE TABLE IF NOT EXISTS activity(
        id INTEGER PRIMARY KEY, stamp REAL NOT NULL, scope TEXT NOT NULL, item BLOB NOT NULL
      );
      """)
    // Closing an unsuccessful transaction rolls it back. An audit error
    // never changes the outcome of the original transfer.
    let result = try operation(db)
    try Self.exec(db, "COMMIT;")
    return result
  }

  private static func exec(_ db: OpaquePointer, _ sql: String) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
  }
  private static func statement(
    _ db: OpaquePointer, _ sql: String,
    _ run: (OpaquePointer) throws -> Void
  ) throws {
    var ptr: OpaquePointer?
    defer { sqlite3_finalize(ptr) }
    guard sqlite3_prepare_v2(db, sql, -1, &ptr, nil) == SQLITE_OK,
      let stmt = ptr
    else { throw failure }
    try run(stmt)
  }

  private static func trim(_ db: OpaquePointer, now: Date) throws {
    try statement(
      db,
      """
      DELETE FROM activity WHERE stamp < ?1 OR
        id <= (SELECT id FROM activity ORDER BY id DESC LIMIT 1 OFFSET ?2);
      """
    ) { stmt in
      guard sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970 - lifetime) == SQLITE_OK,
        sqlite3_bind_int(stmt, 2, Int32(limit)) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE
      else { throw failure }
    }
  }

  func record(
    _ action: Action, _ result: Result, path: String, to destination: String? = nil,
    version: String? = nil, now: Date = Date()
  ) {
    guard enabled else { return }
    do {
      for name in [path, destination].compactMap({ $0 }) {
        guard !name.isEmpty, name.utf8.count <= 4096,
          try pathParts(name).joined(separator: "/").utf8.elementsEqual(name.utf8)
        else { throw Self.failure }
      }
      // Opaque server version tokens are not necessarily safe to display.
      // Retain only a scoped reference to an observed version.
      let fingerprint: String?
      if let version, !version.isEmpty, result == .local || result == .confirmed {
        fingerprint = SHA256.hash(data: Data((scope + "\0" + version).utf8)).prefix(8)
          .map { String(format: "%02x", $0) }.joined()
      } else {
        fingerprint = nil
      }
      let payload = try PropertyListEncoder().encode(
        Item(
          id: UUID(), date: now, path: path, destination: destination, action: action,
          result: result, version: fingerprint))
      _ = try transaction(create: true) { db in
        try Self.statement(db, "INSERT INTO activity(stamp,scope,item) VALUES(?1,?2,?3)") { stmt in
          let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
          guard sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970) == SQLITE_OK,
            sqlite3_bind_text(stmt, 2, scope, -1, copy) == SQLITE_OK,
            payload.withUnsafeBytes({
              sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), copy)
            }) == SQLITE_OK,
            sqlite3_step(stmt) == SQLITE_DONE
          else { throw Self.failure }
        }
        try Self.trim(db, now: now)
      }
    } catch { incomplete.withLock { $0 = true } }
  }

  @concurrent package func items(now: Date = Date()) async throws -> [Item] {
    try transaction(create: false) { db in
      try Self.trim(db, now: now)
      var items = [Item]()
      try Self.statement(db, "SELECT item FROM activity WHERE scope=?1 ORDER BY id DESC LIMIT ?2") {
        stmt in
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, scope, -1, copy) == SQLITE_OK,
          sqlite3_bind_int(stmt, 2, Int32(Self.limit)) == SQLITE_OK
        else { throw Self.failure }
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
          try Task.checkCancellation()
          let count = Int(sqlite3_column_bytes(stmt, 0))
          guard (1...65536).contains(count), let bytes = sqlite3_column_blob(stmt, 0),
            let item = try? PropertyListDecoder().decode(
              Item.self,
              from: Data(bytes: bytes, count: count))
          else { throw Self.failure }
          items.append(item)
          code = sqlite3_step(stmt)
        }
        guard code == SQLITE_DONE else { throw Self.failure }
      }
      return items
    } ?? []
  }

  package static func clear(profileID: UUID) throws {
    var profile = Profile()
    profile.id = profileID
    try FileHistory(profile).clear()
  }

  /// Clear every destination previously used by this profile ID.
  package func clear() throws {
    _ = try transaction(create: false) { db in try Self.exec(db, "DELETE FROM activity;") }
    incomplete.withLock { $0 = false }
  }
}
