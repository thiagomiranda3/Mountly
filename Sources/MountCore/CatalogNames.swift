import CMount
import Foundation

/// Duplicate detection spans every page of one directory. SQLite's unnamed
/// temporary database can spill to disk. It is never used to serve a file.
final class CatalogNames {
  private let db: OpaquePointer
  private let insert: OpaquePointer
  private let find: OpaquePointer
  init() throws {
    var connection: OpaquePointer?
    let flags =
      SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_FULLMUTEX
    guard sqlite3_open_v2("", &connection, flags, nil) == SQLITE_OK, let connection else {
      sqlite3_close(connection)
      throw CatalogFile.full
    }
    var a: OpaquePointer?
    var b: OpaquePointer?
    let schema = """
      PRAGMA page_size=4096;
      PRAGMA max_page_count=131072;
      PRAGMA cache_size=-2048;
      PRAGMA cache_spill=256;
      PRAGMA mmap_size=0;
      PRAGMA journal_mode=OFF;
      PRAGMA synchronous=OFF;
      CREATE TABLE names(canonical TEXT PRIMARY KEY, folded TEXT UNIQUE, original TEXT NOT NULL) WITHOUT ROWID;
      BEGIN;
      """
    guard sqlite3_exec(connection, schema, nil, nil, nil) == SQLITE_OK,
      sqlite3_prepare_v2(connection, "INSERT INTO names VALUES (?,?,?)", -1, &a, nil) == SQLITE_OK,
      sqlite3_prepare_v2(
        connection, "SELECT original FROM names WHERE canonical=? OR folded=? LIMIT 1", -1, &b, nil)
        == SQLITE_OK,
      let a, let b
    else {
      sqlite3_finalize(a)
      sqlite3_finalize(b)
      sqlite3_close(connection)
      throw CatalogFile.full
    }
    db = connection
    insert = a
    find = b
  }
  deinit {
    sqlite3_finalize(insert)
    sqlite3_finalize(find)
    sqlite3_close(db)
  }

  func check(_ name: String, folder: String) throws {
    let canonical = name.precomposedStringWithCanonicalMapping
    let folded = ExFAT.foldedName(name).precomposedStringWithCanonicalMapping
    let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    func bind(_ stmt: OpaquePointer) -> Bool {
      sqlite3_bind_text(stmt, 1, canonical, -1, copy) == SQLITE_OK
        && sqlite3_bind_text(stmt, 2, folded, -1, copy) == SQLITE_OK
    }
    guard sqlite3_reset(insert) == SQLITE_OK, bind(insert),
      sqlite3_bind_text(insert, 3, name, -1, copy) == SQLITE_OK
    else { throw CatalogFile.full }
    let result = sqlite3_step(insert)
    if result == SQLITE_DONE { return }
    if result == SQLITE_CONSTRAINT, bind(find), sqlite3_step(find) == SQLITE_ROW,
      let first = sqlite3_column_text(find, 0)
    {
      throw Compatibility.collision(in: folder, String(cString: first), name)
    }
    throw CatalogFile.full
  }
}
