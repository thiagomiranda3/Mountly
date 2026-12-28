import CMount
import Foundation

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
  private final class Response {
    var fields = [String: String]()
    static let visit: response_header_fn = { context, name, value in
      guard let context, let name, let value,
        let key = String(validatingCString: name)?.lowercased()
      else { return 0 }
      let selfRef = Unmanaged<Response>.fromOpaque(context).takeUnretainedValue()
      guard
        S3Metadata.fields.contains(key) || key.hasPrefix("x-amz-meta-")
          || ["etag", "x-amz-missing-meta", "x-amz-version-id", "x-amz-server-side-encryption"]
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

  static func response(_ handle: OpaquePointer, expected: String?) throws -> [String: String] {
    let bag = Response()
    guard
      channel_visit_response_headers(
        handle, Response.visit,
        Unmanaged.passUnretained(bag).toOpaque()) == 1, let tag = bag.fields["etag"],
      bag.fields["content-type"] != nil, (bag.fields["x-amz-missing-meta"] ?? "0") == "0",
      !bag.fields.keys.contains(where: { $0.hasPrefix("x-amz-object-lock-") }),
      (bag.fields["x-amz-server-side-encryption"] ?? "AES256") == "AES256"
    else { throw unavailable }
    if let expected, !tag.utf8.elementsEqual(expected.utf8) {
      throw Failure(L("Destino modificado."), 412)
    }
    return bag.fields
  }

  init(fields: [String: String], tags: Data) throws {
    var headers = [String]()
    for (name, value) in fields.sorted(by: { $0.key < $1.key })
    where Self.fields.contains(name) || name.hasPrefix("x-amz-meta-") {
      guard name.wholeMatch(of: /[a-z0-9._-]+/) != nil, !value.isEmpty,
        value.utf8.allSatisfy({ (32...126).contains($0) })
      else { throw Self.unavailable }
      headers.append(name + ": " + value)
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
  func s3Metadata(_ url: String, matching etag: String?) throws -> S3Metadata {
    do {
      try call(url, method: "HEAD", headers: etag.map { ["If-Match: " + $0] } ?? [])
      guard let handle else { throw S3Metadata.unavailable }
      let fields = try S3Metadata.response(handle, expected: etag)
      var query = "?tagging="
      if let version = fields["x-amz-version-id"], version != "null" {
        query += "&versionId=" + escape(version)
      }
      let tags = try call(url + query)
      return try S3Metadata(fields: fields, tags: tags)
    } catch let error as Failure where error.status == 412 { throw error } catch {
      throw S3Metadata.unavailable
    }
  }

  func confirmMetadata(_ attributes: S3Metadata, url: String, etag: String?) throws {
    guard try s3Metadata(url, matching: etag) == attributes else {
      throw Failure(L("Os metadados do S3 mudaram. Confira as versões antes de continuar."), 412)
    }
  }
}
