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
  func recycle(_ info: S3ObjectInfo, to dest: String, check: () throws -> Void) throws {
    let path = info.path
    let entry = info.entry
    guard let version = info.version, !info.protected, info.state == .online,
      info == (try objectInfo(path, entry: entry, session: info.session))
    else { throw S3Trash.unavailable }
    if p.requiresS3RemovalHistory {
      try removalHistory(path, entry: entry, version: version, tag: entry.etag, check: check)
    } else {
      guard let source = try history(path, after: nil, limit: 4).versions.first(where: { $0.latest }),
        source.downloadable, source.id.utf8.elementsEqual(version.utf8),
        source.entry.etag.utf8.elementsEqual(entry.etag.utf8),
        source.entry.size == entry.size
      else { throw S3Trash.unavailable }
    }
    try check()
    let copy = try copyS3(path, dest, entry: entry, check: check)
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
    // Require the exact source version at the last HEAD before conditional DELETE.
    try deleteS3(path, entry: entry, expectedVersion: version, check: check)
    try check()
    if !p.requiresS3RemovalHistory {
      let after = try history(path, after: nil, limit: 4)
      guard after.versions.contains(where: { $0.latest && $0.deleted }),
        after.versions.contains(where: { $0.downloadable && $0.id.utf8.elementsEqual(version.utf8) })
      else {
        throw Failure(L("Remoção não confirmada. Confira as duas versões no servidor."))
      }
    }
    _ = try versionData(retained, offset: 0, count: 0)
    try check()
  }
}
