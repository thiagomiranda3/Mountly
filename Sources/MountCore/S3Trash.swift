import Foundation

/// A sibling avoids changing the prefix policy and requires no separate index.
/// A matching name only suggests a restore path. Restore still requires approval
/// and always creates a new object, leaving the retained copy alone.
package enum S3Trash {
  private static let prefix = "Mountly-Trash-"

  package static func original(_ path: String) -> String? {
    guard let parts = try? pathParts(path), parts.joined(separator: "/") == path,
      let name = parts.last, name.hasPrefix(prefix)
    else { return nil }
    let suffix = name.dropFirst(prefix.count)
    guard suffix.count > 37, suffix.dropFirst(36).first == "-",
      UUID(uuidString: String(suffix.prefix(36))) != nil
    else { return nil }
    let target = String(suffix.dropFirst(37))
    guard validComponent(target) else { return nil }
    return parent(path).appendingRemote(target)
  }

  package static func destination(_ path: String) -> String? {
    guard original(path) == nil, let name = try? pathParts(path).last else { return nil }
    let dest = parent(path).appendingRemote(prefix + UUID().uuidString + "-" + name)
    guard let decoded = original(dest), decoded.utf8.elementsEqual(path.utf8) else { return nil }
    return dest
  }

  package static var unavailable: Failure {
    Failure(
      L("A lixeira requer versões imutáveis, acesso ao histórico e um nome de destino livre."), 412)
  }
}

extension Remote {
  func recycle(
    _ info: S3ObjectInfo, to dest: String, delivered: FinderDelivery?,
    reading session: Storage.ReadSession, check: () throws -> Void
  ) throws {
    let path = info.path
    let entry = info.entry
    try session.check()
    try session.owner.checkSession(info.session)
    guard let version = info.version, !info.protected, info.state == .online,
      info == (try objectInfo(path, entry: entry, session: info.session))
    else { throw S3Trash.unavailable }
    let pinned = try relocationRevision(path, entry: entry, check: check)
    guard version.utf8.elementsEqual(pinned.version.utf8) else { throw S3Trash.unavailable }
    let operation = S3Relocation(path, entry: entry, to: dest, original: pinned)
    try check()
    let copy = try copyS3(
      path, dest, entry: entry, relocating: operation, finderTrash: delivered.map { ($0, session) },
      check: check)
    let saved = try objectInfo(dest, entry: copy, session: info.session)
    guard let stored = saved.version,
      let retained = try history(dest, after: nil, limit: 4).versions.first(where: { $0.latest }),
      retained.downloadable, retained.id.utf8.elementsEqual(stored.utf8),
      retained.entry.etag.utf8.elementsEqual(copy.etag.utf8),
      retained.entry.size == entry.size
    else { throw S3Trash.unavailable }
    _ = try versionData(retained, offset: 0, count: 0)
    try check()
    #if DEBUG
      onWriteStage?("trashStored")
    #endif
    try check()
    try operation.confirmCopy(copy, on: self)
    try operation.confirmSource(on: self)
    // Require the exact source version at the last HEAD before conditional DELETE.
    try deleteS3(path, entry: entry, expectedVersion: version, check: check)
    try check()
    try operation.confirmSource(on: self, underMarker: true)
    try operation.confirmCopy(copy, on: self)
    _ = try versionData(retained, offset: 0, count: 0)
    try check()
  }
}
