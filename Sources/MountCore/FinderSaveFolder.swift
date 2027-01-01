import Foundation
import Synchronization

/// A directory created by this mount for one native document save. Its
/// spelling alone is never proof of ownership. Only a completed move or a
/// package refused before creation can qualify. Recheck the entire inventory.
final class FinderSaveFolder: Sendable {
  let path: String
  let archive: String

  private struct Receipt: Sendable {
    let size: Int64
    let digest: Data?
  }

  private struct Record {
    var marker: String?
    var receipts = [String: Receipt]()
    var published: String?
    var paired: FinderAtomicCompanion?
    var invalid = false
    var attempted = false
    var refusedPackage = false
    var savingPackage: FinderPackageSave?

    var canRetire: Bool {
      guard !invalid else { return false }
      if refusedPackage { return published == nil && receipts.isEmpty }
      return published != nil
    }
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

  /// Register only names chosen by the journal for this exact directory.
  /// A second PUT of a Finder sidecar can displace a nonempty AppleDouble.
  /// It follows the directory to the archive, never an individual DELETE.
  func displaced(_ backup: String, previous: Entry? = nil, digest: Data? = nil) {
    state.withLock { record in
      guard parent(backup).utf8.elementsEqual(path.utf8), let name = backup.remoteName,
        record.receipts.count < 8, record.receipts[name] == nil
      else {
        record.invalid = true
        return
      }
      if let previous, let digest, digest.count == 32, !previous.directory,
        previous.name.hasPrefix("._"), (1...(4 << 20)).contains(previous.size),
        name.hasPrefix(".Mountly-metadata-")
      {
        record.receipts[name] = Receipt(size: previous.size, digest: digest)
      } else if previous == nil, digest == nil, name.hasPrefix(FinderReservations.prefix) {
        record.receipts[name] = Receipt(size: 0, digest: nil)
      } else {
        record.invalid = true
      }
    }
  }

  /// When AppKit enumerates its scratch folder, do not hand it an internal
  /// backup to unlink. Check the full content, not just the name and size.
  func visible(_ entries: [Entry], on storage: Storage, session: UInt64) async throws -> [Entry] {
    if storage.profile.kind == .s3 { return entries.filter { !isMarker($0) } }
    let receipts = state.withLock { $0.receipts }
    guard receipts.values.contains(where: { $0.digest != nil }) else { return entries }
    var visible = [Entry]()
    for entry in entries {
      if !entry.directory, let receipt = receipts[entry.name], let digest = receipt.digest,
        entry.size == receipt.size,
        try await storage.comparisonDigest(
          path.appendingRemote(entry.name), entry: entry, session: session) == digest
      {
        continue
      }
      visible.append(entry)
    }
    return visible
  }

  func pair(for target: String) -> FinderAtomicCompanion? {
    state.withLock { record in
      guard !record.invalid, let saved = record.paired, saved.path == target else { return nil }
      return saved
    }
  }

  func moved(_ source: String, to destination: String, pair: FinderAtomicCompanion? = nil) {
    guard parent(source).utf8.elementsEqual(path.utf8),
      parent(destination).utf8.elementsEqual(parent(path).utf8),
      let name = source.remoteName, destination.remoteName == name,
      !name.hasPrefix("._")
    else { return }
    state.withLock { record in
      if let package = record.savingPackage,
        !package.source.utf8.elementsEqual(source.utf8)
          || !package.target.utf8.elementsEqual(destination.utf8)
      {
        record.invalid = true
        return
      }
      if record.published != nil { record.invalid = true }
      record.published = name
      if pair?.document == destination { record.paired = pair }
    }
  }

  func prepare(_ package: FinderPackageSave) throws {
    try state.withLock { record in
      guard !record.invalid, record.published == nil, !record.refusedPackage,
        !record.attempted, record.savingPackage == nil, record.receipts.isEmpty,
        parent(package.source).utf8.elementsEqual(path.utf8)
      else { throw FinderDocumentSave.packageRefused }
      record.savingPackage = package
    }
  }

  func package(at source: String, session: UInt64) -> FinderPackageSave? {
    state.withLock { record in
      guard !record.invalid, !record.refusedPackage, !record.attempted, record.published == nil,
        let package = record.savingPackage, package.session == session,
        package.source.utf8.elementsEqual(source.utf8)
      else { return nil }
      return package
    }
  }

  /// The nested MKCOL failed before it reached the server. AppKit may
  /// now discard its wrapper. No reservation or file may travel with it,
  /// even if another save starts before DELETE.
  func refusedPackage(at child: String) {
    guard parent(child).utf8.elementsEqual(path.utf8), child.remoteName != nil else { return }
    state.withLock { record in
      if record.savingPackage != nil { record.invalid = true }
      record.refusedPackage = true
    }
  }

  /// The Mac can retry DELETE after losing the first reply. Do not
  /// reissue a mutation, even if the directory now looks empty again.
  func beginCleanup() -> Bool {
    state.withLock { record in
      guard record.canRetire, !record.attempted else { return false }
      record.attempted = true
      return true
    }
  }

  func require(
    _ entries: [Entry], at original: String,
    digest: (Entry) throws -> Data = { _ in throw Storage.deleteBlocked }
  ) throws {
    let receipts = try state.withLock { record in
      guard record.canRetire, path.utf8.elementsEqual(original.utf8),
        entries.count == record.receipts.count
      else { throw Storage.deleteBlocked }
      return record.receipts
    }
    var seen = Set<String>()
    for item in entries {
      guard !item.directory, let proof = receipts[item.name], item.size == proof.size,
        seen.insert(item.name).inserted
      else { throw Storage.deleteBlocked }
      if let expected = proof.digest {
        guard try digest(item) == expected else { throw Storage.deleteBlocked }
      }
    }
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
    func verify(_ folder: String) throws {
      try require(remote.list(folder), at: source) { entry in
        try check()
        return try remote.publicationDigest(
          folder.appendingRemote(entry.name), entry: entry, check: check)
      }
    }
    try verify(source)
    try check()
    do {
      try remote.move(source, target, entry: entry, check: check)
      try check()
      let siblings = try remote.list(parent(target))
      guard siblings.contains(where: { $0.directory && $0.name == target.remoteName }),
        !siblings.contains(where: { $0.name == source.remoteName })
      else { throw Storage.deleteBlocked }
      try check()
      try verify(target)
    } catch {
      // The server might already have completed the rename. Never retry or
      // recursively remove either name. Give the user both paths to check.
      throw Failure(L("Confira a pasta original e a pasta de salvamento") + " " + target, 502)
    }
  }
}
