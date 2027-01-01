import CMount
import Foundation

extension Profile {
  /// Rely on If-Match alone only at the built-in AWS endpoint.
  package var requiresS3RemovalHistory: Bool {
    kind == .s3 && (!host.isEmpty || allowPlain || port != 443)
  }
}

/// A compatible server can accept a stale If-Match and create a delete
/// marker over a peer's write. Bind that marker to the response and
/// compare the surrounding revisions, including writes racing the last HEAD.
struct S3Removal {
  let source: S3Revision
  let prior: Set<Data>
  static let window = 8

  static var unavailable: Failure {
    Failure(
      L(
        "Para remover ou mover neste serviço S3, o Mountly precisa confirmar o versionamento ativo e acessar o histórico. Copie e mantenha o original."
      ), 409)
  }

  static var conflict: Failure {
    Failure(
      L(
        "Exclusão sem confirmação. Confira o histórico no S3. Uma edição mais recente pode estar oculta por um marcador de exclusão."
      ), 409)
  }

  static func enabled(_ data: Data) throws -> Bool {
    guard let top = try Listing.document(data).rootElement(),
      top.localName == "VersioningConfiguration",
      Listing.children(top, "Status").count == 1
    else { return false }
    return Listing.value(top, "Status") == "Enabled"
  }

  init(_ versions: [S3Revision], version: String, tag: String, size: Int64) throws {
    let currents = versions.filter(\.latest)
    guard currents.count == 1, let current = currents.first, current.downloadable,
      current.id.utf8.elementsEqual(version.utf8),
      current.entry.etag.utf8.elementsEqual(tag.utf8), current.entry.size == size
    else { throw Self.unavailable }
    source = current
    prior = Set(versions.map { Data($0.id.utf8) })
  }

  func requireMarker(_ versions: [S3Revision], matching: String) throws {
    let added = versions.filter { !prior.contains(Data($0.id.utf8)) }
    guard added.count == 1, let marker = added.first, marker.latest, marker.deleted,
      marker.id != "null", marker.id.utf8.elementsEqual(matching.utf8),
      versions.filter(\.latest).count == 1,
      versions.contains(where: {
        $0.downloadable && $0.id.utf8.elementsEqual(source.id.utf8)
          && $0.entry.etag.utf8.elementsEqual(source.entry.etag.utf8)
          && $0.entry.size == source.entry.size
      })
    else { throw Self.conflict }
  }
}

extension Remote {
  @discardableResult
  func removalHistory(
    _ path: String, entry: Entry, version: String?, tag: String,
    requireVersion: Bool = false, check: () throws -> Void
  ) throws -> S3Removal? {
    guard requireVersion || p.requiresS3RemovalHistory else { return nil }
    guard let version, !version.isEmpty, version != "null" else {
      if entry.directory { throw Failure(unversionedS3Marker: S3Removal.unavailable.message) }
      throw S3Removal.unavailable
    }
    try check()
    do {
      var bucket = p
      bucket.root = ""
      let config = try call(bucket.url("", directory: true) + "?versioning=", listing: true)
      guard try S3Removal.enabled(config) else { throw S3Removal.unavailable }
      try check()
      let page = try history(path, after: nil, limit: S3Removal.window, directory: entry.directory)
      let proof = try S3Removal(
        page.versions, version: version, tag: tag, size: entry.directory ? 0 : entry.size)
      try check()
      // A current HEAD or list alone does not establish that an older
      // revision can be accessed using this account.
      let url = try p.url(path, directory: entry.directory) + "?versionId=" + escape(version)
      try call(url, method: "HEAD", headers: ["If-Match: " + tag])
      guard let handle, channel_has_version(handle, version) == 1 else {
        throw S3Removal.unavailable
      }
      let fields = try S3Metadata.response(handle, expected: tag, inspectOnly: true)
      guard fields["content-length"] == String(proof.source.entry.size) else {
        throw S3Removal.unavailable
      }
      if S3Metadata.protected(fields) { throw S3Metadata.locked }
      return proof
    } catch is CancellationError {
      throw CancellationError()
    } catch let failure as Failure where [412, 423].contains(failure.status) {
      throw failure
    } catch {
      try check()
      throw S3Removal.unavailable
    }
  }

  func confirmRemoval(_ proof: S3Removal, directory: Bool) throws {
    guard let handle else { throw S3Removal.conflict }
    let marker = try S3Metadata.deletionMarker(handle)
    do {
      let post = try history(
        proof.source.path, after: nil, limit: S3Removal.window, directory: directory)
      try proof.requireMarker(post.versions, matching: marker)
    } catch {
      throw S3Removal.conflict
    }
  }
}
