import CMount
import Foundation

package struct S3Revision: Sendable, Identifiable {
  package let id: String
  package let path: String
  package let deleted: Bool
  package let latest: Bool
  package let entry: Entry
  let target: String
  package var downloadable: Bool { !deleted && id != "null" && entry.versioned }
}
package struct S3Cursor: Hashable, Sendable {
  fileprivate let key: String, version: String
}
package struct S3History: Sendable {
  package let versions: [S3Revision]
  package let next: S3Cursor?
}

extension Listing {
  static func versions(_ data: Data, profile: Profile, path: String, directory: Bool = false) throws
    -> S3History
  {
    let key = try profile.path(path) + (directory ? "/" : "")
    let invalid = Failure(L("Listagem incompleta."))
    guard let top = try document(data).rootElement(), top.localName == "ListVersionsResult",
      children(top, "IsTruncated").count == 1,
      ["true", "false"].contains(value(top, "IsTruncated"))
    else { throw invalid }
    let iso = ISO8601DateFormatter()
    let basic = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var versions = [S3Revision]()
    var ids = Set<String>()
    var seenSibling = false
    let target = profile.recoveryTarget(path)
    for item in top.children ?? []
    where item.localName == "Version" || item.localName == "DeleteMarker" {
      let required =
        ["Key", "VersionId", "LastModified", "IsLatest"]
        + (item.localName == "Version" ? ["Size", "ETag"] : [])
      guard required.allSatisfy({ children(item, $0).count == 1 }) else { throw invalid }
      let listed = value(item, "Key")
      guard listed.utf8.starts(with: key.utf8) else { throw invalid }
      guard listed.utf8.elementsEqual(key.utf8) else {
        seenSibling = true
        continue
      }
      let deleted = item.localName == "DeleteMarker"
      let id = value(item, "VersionId")
      let stamp = value(item, "LastModified")
      let latest = value(item, "IsLatest")
      guard !id.isEmpty, id.utf8.count <= 1024,
        id.rangeOfCharacter(from: .controlCharacters) == nil,
        ids.insert(id).inserted, ["true", "false"].contains(latest),
        let date = iso.date(from: stamp) ?? basic.date(from: stamp),
        let size = deleted ? Int64(0) : Int64(value(item, "Size")), size >= 0
      else { throw invalid }
      let entry = Entry(
        name: path.remoteName ?? "", size: size, modified: date,
        etag: value(item, "ETag"))
      versions.append(
        S3Revision(
          id: id, path: path, deleted: deleted, latest: latest == "true", entry: entry,
          target: target))
    }
    var next: S3Cursor?
    if value(top, "IsTruncated") == "true" && !seenSibling {
      let marker = value(top, "NextVersionIdMarker")
      // Key markers can contain opaque server-side continuation data.
      let keyMarker = value(top, "NextKeyMarker")
      guard !keyMarker.isEmpty, keyMarker.utf8.count <= 8192, !marker.isEmpty,
        marker.utf8.count <= 1024
      else { throw invalid }
      next = S3Cursor(key: keyMarker, version: marker)
    }
    return S3History(
      versions: versions.sorted { $0.entry.modified > $1.entry.modified }, next: next)
  }
}

extension Remote {
  func history(_ path: String, after: S3Cursor?, limit: Int, directory: Bool = false) throws
    -> S3History
  {
    guard p.kind == .s3, !path.isEmpty, try pathParts(path).joined(separator: "/") == path,
      (1...60).contains(limit)
    else { throw Failure(L("Caminho inválido.")) }
    var base = p
    base.root = ""
    let prefix = escape(try p.path(path) + (directory ? "/" : ""))
    var params = ["max-keys=" + String(limit), "prefix=" + prefix, "versions="]
    if let after {
      params.append("key-marker=" + escape(after.key))
      params.append("version-id-marker=" + escape(after.version))
    }
    let data = try call(
      base.url("", directory: true) + "?" + params.sorted().joined(separator: "&"), listing: true)
    let page = try Listing.versions(data, profile: p, path: path, directory: directory)
    if let after, page.next == after { throw Failure(L("Página repetida.")) }
    return page
  }

  func versionData(
    _ revision: S3Revision, offset: Int64, count: Int, watch: VersionRead? = nil
  ) throws -> Data {
    guard p.kind == .s3, revision.target == p.recoveryTarget(revision.path), revision.downloadable,
      count >= 0, count <= 1 << 20, offset >= 0, offset <= revision.entry.size - Int64(count)
    else { throw Failure(L("Pendência incompatível.")) }
    let url = try p.url(revision.path) + "?versionId=" + escape(revision.id)
    let bytes = try call(
      url, method: count == 0 ? "HEAD" : "GET",
      headers: ["If-Match: " + revision.entry.etag], start: offset, count: count,
      fullSize: revision.entry.size, version: revision.entry.etag, versionRead: watch)
    guard let handle, channel_has_version(handle, revision.id) == 1,
      String(cString: channel_etag(handle)).utf8.elementsEqual(revision.entry.etag.utf8),
      bytes.count == count
    else {
      throw Failure(L("O servidor não confirmou a versão escolhida."), 412)
    }
    readBytes += Int64(bytes.count)
    return bytes
  }
}
