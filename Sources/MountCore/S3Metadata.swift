import CMount
import Foundation

/// Limit publication to classes that allow immediate content verification.
package enum S3StorageClass: String, Codable, CaseIterable, Sendable {
  case standard = "STANDARD"
  case standardIA = "STANDARD_IA"
  case intelligent = "INTELLIGENT_TIERING"

  var headers: [String] { ["x-amz-storage-class: " + rawValue] }
  static var mismatch: Failure {
    Failure(L("O S3 não confirmou a classe escolhida. Confira o objeto antes de reenviar."), 409)
  }
}

extension Profile {
  func uploadClass(replacing: Bool) -> S3StorageClass? {
    guard kind == .s3, !replacing || changeClassOnReplacement == true else { return nil }
    return s3Class
  }
}

/// Only copy known object attributes. Request, routing, and credential
/// headers must never be replayed from a response.
struct S3Metadata: Equatable {
  private static let fields: Set<String> = [
    "content-type", "content-disposition", "content-encoding", "content-language",
    "cache-control", "expires", "x-amz-website-redirect-location", "x-amz-storage-class",
  ]
  static var unavailable: Failure {
    Failure(
      L("Não foi possível preservar os metadados ou as tags do S3. Salve com outro nome."), 409)
  }
  let headers: [String]
  private(set) var storageClass: String
  func selecting(_ selection: S3StorageClass?) -> Self {
    var result = self
    if let selection { result.storageClass = selection.rawValue }
    return result
  }
  // HEAD omits STANDARD. Never let an existing Standard object silently
  // pick up a different bucket default on replacement or copy.
  var writeHeaders: [String] {
    headers + ["x-amz-storage-class: " + storageClass]
  }
  private final class Response {
    var fields = [String: String]()
    static let visit: response_header_fn = { context, name, value in
      guard let context, let name, let value,
        let key = String(validatingCString: name)?.lowercased()
      else { return 0 }
      let selfRef = Unmanaged<Response>.fromOpaque(context).takeUnretainedValue()
      guard
        S3Metadata.fields.contains(key) || key.hasPrefix("x-amz-meta-")
          || [
            "etag", "content-length", "last-modified", "x-amz-restore", "x-amz-archive-status",
            "x-amz-missing-meta",
            "x-amz-version-id", "x-amz-server-side-encryption", "x-amz-delete-marker",
          ]
          .contains(key)
          || key.hasPrefix("x-amz-object-lock-")
      else { return 1 }
      guard key.wholeMatch(of: /[a-z0-9._-]+/) != nil, selfRef.fields[key] == nil,
        let text = String(validatingCString: value), !text.isEmpty,
        text.utf8.allSatisfy({ (32...126).contains($0) })
      else { return 0 }
      selfRef.fields[key] = text
      return 1
    }
  }

  static func publishedVersion(_ handle: OpaquePointer) throws -> String {
    let bag = Response()
    guard channel_visit_response_headers(
      handle, Response.visit, Unmanaged.passUnretained(bag).toOpaque()) == 1,
      bag.fields["x-amz-delete-marker"] == nil,
      let version = bag.fields["x-amz-version-id"], version != "null"
    else { throw S3MoveRecovery.unconfirmed }
    return version
  }

  static func deletionMarker(_ handle: OpaquePointer) throws -> String {
    let bag = Response()
    guard
      channel_visit_response_headers(
        handle, Response.visit, Unmanaged.passUnretained(bag).toOpaque()) == 1,
      bag.fields["x-amz-delete-marker"] == "true",
      let id = bag.fields["x-amz-version-id"], id != "null"
    else { throw S3Removal.conflict }
    return id
  }

  static func protected(_ fields: [String: String]) -> Bool {
    fields.contains { key, value in
      key.hasPrefix("x-amz-object-lock-")
        && !(key == "x-amz-object-lock-legal-hold" && value == "OFF")
    }
  }

  static var locked: Failure {
    Failure(
      L(
        "O S3 informou proteção do objeto. A operação foi interrompida. Confira a retenção e as versões no servidor."
      ), 423)
  }

  static func response(_ handle: OpaquePointer, expected: String?, inspectOnly: Bool = false) throws
    -> [String: String]
  {
    let bag = Response()
    guard
      channel_visit_response_headers(
        handle, Response.visit,
        Unmanaged.passUnretained(bag).toOpaque()) == 1, let tag = bag.fields["etag"],
      inspectOnly
        || (bag.fields["content-type"] != nil && (bag.fields["x-amz-missing-meta"] ?? "0") == "0"
          && (bag.fields["x-amz-server-side-encryption"] ?? "AES256") == "AES256")
    else { throw unavailable }
    if let expected, !tag.utf8.elementsEqual(expected.utf8) {
      throw Failure(L("Destino modificado."), 412)
    }
    if !inspectOnly && protected(bag.fields) { throw locked }
    return bag.fields
  }

  init(fields: [String: String], tags: Data) throws {
    storageClass = fields["x-amz-storage-class"] ?? "STANDARD"
    guard storageClass.wholeMatch(of: /[A-Z0-9_]{1,64}/) != nil else { throw Self.unavailable }
    var headers = [String]()
    for (name, value) in fields.sorted(by: { $0.key < $1.key })
    where Self.fields.contains(name) || name.hasPrefix("x-amz-meta-") {
      guard name.wholeMatch(of: /[a-z0-9._-]+/) != nil, !value.isEmpty,
        value.utf8.allSatisfy({ (32...126).contains($0) })
      else { throw Self.unavailable }
      if name != "x-amz-storage-class" { headers.append(name + ": " + value) }
    }
    guard let root = try Listing.document(tags).rootElement(), root.localName == "Tagging",
      Listing.children(root, "TagSet").count == 1, let set = Listing.children(root, "TagSet").first
    else { throw Self.unavailable }
    var encoded = [String: String]()
    for element in (set.children ?? []) where element.kind == .element {
      guard element.localName == "Tag", Listing.children(element, "Key").count == 1,
        Listing.children(element, "Value").count == 1
      else { throw Self.unavailable }
      let key = escape(Listing.value(element, "Key"))
      guard !key.isEmpty, encoded[key] == nil, encoded.count < 10 else { throw Self.unavailable }
      encoded[key] = escape(Listing.value(element, "Value"))
    }
    if !encoded.isEmpty {
      let values = encoded.keys.sorted().map { $0 + "=" + (encoded[$0] ?? "") }
      headers.append("x-amz-tagging: " + values.joined(separator: "&"))
    }
    self.headers = headers
  }
}

extension Remote {
  // A CommonPrefix has no validator. Re-read the actual marker and only
  // remove a zero-byte object, conditional on the exact ETag returned.
  func deleteS3(
    _ path: String, entry: Entry, expectedVersion: String? = nil, check: () throws -> Void
  ) throws {
    let url = try p.url(path, directory: entry.directory)
    let previous = try entry.directory ? nil : entry.writeValidator(.s3)
    try call(url, method: "HEAD", headers: previous.map { ["If-Match: " + $0] } ?? [])
    guard let handle else { throw S3Metadata.unavailable }
    let fields = try S3Metadata.response(handle, expected: previous, inspectOnly: true)
    if S3Metadata.protected(fields) { throw S3Metadata.locked }
    if let expectedVersion,
      fields["x-amz-version-id"]?.utf8.elementsEqual(expectedVersion.utf8) != true
    {
      throw S3Trash.unavailable
    }
    guard let tag = fields["etag"], Entry(name: path, etag: tag).versioned,
      fields["content-length"] == String(entry.directory ? 0 : entry.size)
    else {
      throw Failure(L("Destino modificado."), 412)
    }
    let proof = try removalHistory(
      path, entry: entry, version: fields["x-amz-version-id"], tag: tag,
      requireVersion: expectedVersion != nil, check: check)
    try check()
    try call(url, method: "DELETE", headers: ["If-Match: " + tag])
    if let proof {
      try check()
      try confirmRemoval(proof, directory: entry.directory)
    }
  }

  /// Use a HEAD for a previously listed object. A changed validator,
  /// timestamp or size requires a fresh listing before serving bytes.
  func confirmsS3Read(_ path: String, entry: Entry) throws -> (
    confirmed: Bool, revision: S3ReadRevision?
  ) {
    guard p.kind == .s3, entry.versioned, !entry.directory,
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true
    else { return (false, nil) }
    do {
      try call(p.url(path), method: "HEAD")
    } catch let error as Failure where [405, 501].contains(error.status) {
      return (false, nil)
    }
    guard let handle else { throw S3Metadata.unavailable }
    let fields = try S3Metadata.response(handle, expected: nil, inspectOnly: true)
    let confirmed =
      fields["etag"]?.utf8.elementsEqual(entry.etag.utf8) == true
      && fields["content-length"] == String(entry.size)
      && fields["last-modified"] == httpDateFormatter().string(from: entry.modified)
    return (confirmed, confirmed ? S3ReadRevision(path: path, entry: entry, fields: fields) : nil)
  }

  func confirmCatalogObject(_ path: String, entry: Entry) throws {
    guard p.usesLargeCatalog, !entry.directory, entry.versioned,
      try pathParts(path).last?.utf8.elementsEqual(entry.name.utf8) == true
    else { throw S3Metadata.unavailable }
    try call(p.url(path), method: "HEAD", headers: ["If-Match: " + entry.etag])
    guard let handle else { throw S3Metadata.unavailable }
    let fields = try S3Metadata.response(handle, expected: entry.etag, inspectOnly: true)
    guard fields["content-length"] == String(entry.size) else {
      throw Failure(L("Arquivo modificado. Remonte o disco local."), 412)
    }
  }

  func objectInfo(_ path: String, entry: Entry, session: Storage.Session) throws -> S3ObjectInfo {
    guard p.kind == .s3, !entry.directory, entry.versioned, !path.isEmpty,
      try pathParts(path).joined(separator: "/") == path
    else { throw S3Metadata.unavailable }
    try call(p.url(path), method: "HEAD", headers: ["If-Match: " + entry.etag])
    guard let handle else { throw S3Metadata.unavailable }
    let fields = try S3Metadata.response(handle, expected: entry.etag, inspectOnly: true)
    return try S3ObjectInfo(profile: p, path: path, entry: entry, fields: fields, session: session)
  }

  func s3Metadata(
    _ url: String, matching etag: String?, reading session: Storage.ReadSession? = nil,
    historical version: String? = nil, onVersion: ((String?) -> Void)? = nil
  ) throws -> S3Metadata {
    // A batch may check the source a second time between COPY and
    // CompleteMultipartUpload. Scope the wake handler to HEAD and GET.
    let prior = readSession
    if let session { readSession = session }
    defer { readSession = prior }
    do {
      let address = url + (version.map { "?versionId=" + escape($0) } ?? "")
      try call(address, method: "HEAD", headers: etag.map { ["If-Match: " + $0] } ?? [])
      guard let handle else { throw S3Metadata.unavailable }
      if let version, channel_has_version(handle, version) != 1 { throw S3Removal.conflict }
      let fields = try S3Metadata.response(handle, expected: etag)
      onVersion?(fields["x-amz-version-id"])
      var query = "?tagging="
      if let version = fields["x-amz-version-id"], version != "null" {
        query += "&versionId=" + escape(version)
      }
      let tags = try call(url + query)
      return try S3Metadata(fields: fields, tags: tags)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as Failure where error.status == 412 || error.status == 423 {
      throw error
    } catch {
      throw S3Metadata.unavailable
    }
  }

  func confirmMetadata(
    _ attributes: S3Metadata, url: String, etag: String?,
    reading session: Storage.ReadSession? = nil
  ) throws {
    guard try s3Metadata(url, matching: etag, reading: session) == attributes else {
      throw Failure(L("Os metadados do S3 mudaram. Confira as versões antes de continuar."), 412)
    }
  }
}
