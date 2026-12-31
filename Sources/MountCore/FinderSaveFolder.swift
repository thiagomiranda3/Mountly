import Foundation
import Synchronization

/// A directory created by this mount for one native document save. Its
/// spelling alone is never proof of ownership. A completed move out and
/// an exact, fresh inventory are required even for an empty directory.
final class FinderSaveFolder: Sendable {
  let path: String
  let archive: String

  private struct Record {
    var marker: String?
    var reservations = Set<String>()
    var published: String?
    var invalid = false
    var attempted = false
  }

  private let state = Mutex(Record())

  static func recognizes(_ name: String) -> Bool {
    name.hasPrefix("(A Document Being Saved By ") && name.hasSuffix(")")
      && name.count > "(A Document Being Saved By )".count
  }

  init?(_ path: String) {
    guard let name = path.remoteName, Self.recognizes(name) else { return nil }
    self.path = path
    archive = parent(path).appendingRemote(".Mountly-save-" + UUID().uuidString)
  }

  // Some versioned S3 servers do not version a key ending in '/'.
  // Keep a regular, independently versioned object inside the temporary
  // prefix. A late child can never be deleted along with this object.
  let markerName = ".Mountly-save-" + UUID().uuidString

  func isMarker(_ entry: Entry) -> Bool {
    !entry.directory && entry.size == 0 && entry.name.utf8.elementsEqual(markerName.utf8)
  }

  /// Only the version returned by our MKCOL's conditional PUT qualifies.
  func created(version: String) {
    state.withLock { record in
      guard record.marker == nil, version != "null", !version.isEmpty else {
        record.invalid = true
        return
      }
      record.marker = version
    }
  }

  func displaced(_ backup: String) {
    state.withLock { record in
      guard parent(backup).utf8.elementsEqual(path.utf8),
        let name = backup.remoteName, name.hasPrefix(FinderReservations.prefix),
        record.reservations.count < 8, record.reservations.insert(name).inserted
      else {
        record.invalid = true
        return
      }
    }
  }

  func moved(_ source: String, to destination: String) {
    guard parent(source).utf8.elementsEqual(path.utf8),
      parent(destination).utf8.elementsEqual(parent(path).utf8),
      let name = source.remoteName, destination.remoteName == name,
      !name.hasPrefix("._")
    else { return }
    state.withLock { record in
      if record.published != nil { record.invalid = true }
      record.published = name
    }
  }

  /// The Mac can retry DELETE after losing the first reply. Do not
  /// reissue a mutation, even if the directory now looks empty again.
  func beginCleanup() -> Bool {
    state.withLock { record in
      guard record.published != nil, !record.attempted else { return false }
      record.attempted = true
      return true
    }
  }

  func require(_ entries: [Entry], at original: String) throws {
    let valid = state.withLock { record in
      !record.invalid && record.published != nil && path.utf8.elementsEqual(original.utf8)
        && entries.count == record.reservations.count
        && entries.allSatisfy {
          !$0.directory && $0.size == 0 && record.reservations.contains($0.name)
        }
        && Set(entries.map(\.name)) == record.reservations
    }
    guard valid else { throw Storage.deleteBlocked }
  }

  func removeMarker(
    at source: String, on remote: Remote, check: () throws -> Void
  ) throws {
    guard remote.p.kind == .s3 else { throw Storage.deleteBlocked }
    let version = try marker(at: source)
    try check()
    let entries = try remote.list(source)
    guard entries.count == 1, let item = entries.first, isMarker(item), item.versioned else {
      throw Storage.deleteBlocked
    }
    try check()
    try remote.deleteS3(
      source.appendingRemote(item.name), entry: item, expectedVersion: version, check: check)
    try check()
    guard try remote.list(source).isEmpty else { throw Storage.deleteBlocked }
  }

  func marker(at source: String) throws -> String {
    try require([], at: source)
    guard let version = state.withLock({ $0.marker }) else { throw Storage.deleteBlocked }
    return version
  }
}

extension FinderSaveFolder {
  /// An unconditional DELETE of a WebDAV collection could remove a peer's
  /// late file. FTP and SFTP lack a conditional unlink of a reservation.
  /// Retain the entire directory under a private sibling name instead.
  /// Check both ends, including entries not projected into Finder.
  func retire(
    _ source: String, entry: Entry, to target: String, on remote: Remote, check: () throws -> Void
  ) throws {
    guard remote.p.kind.usesRename || remote.p.kind == .dav,
      entry.directory, target.utf8.elementsEqual(archive.utf8)
    else { throw Storage.deleteBlocked }
    try check()
    try require(remote.list(source), at: source)
    try check()
    do {
      try remote.move(source, target, entry: entry, check: check)
      try check()
      let siblings = try remote.list(parent(target))
      guard siblings.contains(where: { $0.directory && $0.name == target.remoteName }),
        !siblings.contains(where: { $0.name == source.remoteName })
      else { throw Storage.deleteBlocked }
      try check()
      try require(remote.list(target), at: source)
    } catch {
      // The server might already have completed the rename. Never retry or
      // recursively remove either name. Give the user both paths to check.
      throw Failure(L("Confira a pasta original e a pasta de salvamento") + " " + target, 502)
    }
  }
}
