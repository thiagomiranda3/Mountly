import Foundation

/// A content reference can be rebuilt after restart, without any
/// representation of a write request or an upload credential.
struct DropboxCopyTarget: Sendable {
  let folder: DropboxCopyFolder?
  let name: String
  var path: String { (folder?.path ?? "") + "/" + name }
  var remotePath: String { (folder?.id ?? "") + "/" + name }
  let contentHash: Data
  let hash: String
  let size: Int64

  static func fileName(_ value: String) throws -> String {
    let name = value.precomposedStringWithCanonicalMapping
    guard validComponent(name), !name.contains(":"), !name.contains("\\"),
      !name.hasPrefix("."), !name.hasSuffix("."),
      name == name.trimmingCharacters(in: .whitespacesAndNewlines),
      name.rangeOfCharacter(from: .newlines) == nil
    else {
      throw Failure(L("Escolha um nome de arquivo visível, sem barras nem espaços nas pontas."))
    }
    return name
  }

  init(_ proposed: String, source: CloudCopySource, folder: DropboxCopyFolder? = nil) throws {
    guard let digest = source.dropboxHash else { throw CloudIdentity.unverified }
    try self.init(proposed, size: source.size, contentHash: digest, folder: folder)
  }

  init(_ name: String, size: Int64, contentHash: Data, folder: DropboxCopyFolder? = nil) throws {
    guard Self.accepts(size: size, contentHash: contentHash) else { throw DropboxHTTP.invalid }
    guard folder?.valid != false else { throw DropboxCopyFolder.changed }
    self.folder = folder
    self.name = try Self.fileName(name)
    self.size = size
    self.contentHash = contentHash
    hash = DropboxDigest.hex(contentHash)
    _ = try pathParts(path)
  }

  static func accepts(size: Int64, contentHash: Data) -> Bool {
    guard (0...CloudCopySource.dropboxLimit).contains(size), contentHash.count == 32 else {
      return false
    }
    if size == 0 {
      var empty = DropboxDigest()
      return contentHash == empty.finishBytes()
    }
    return true
  }

  struct Receipt: Equatable, Sendable {
    let id: String
    let version: DropboxVersion
  }

  func receipt(_ data: Data, listing: Bool) throws -> Receipt {
    guard let matching = try observed(data, listing: listing) else { throw DropboxHTTP.changed }
    return matching
  }

  /// nil means a valid file with a different length or content hash.
  /// An invalid response is never evidence of a different file.
  func observed(_ data: Data, listing: Bool) throws -> Receipt? {
    struct Metadata: Decodable {
      let tag: String?
      let path: String
      let name: String
      let id: String
      let revision: String
      let size: Int64
      let hash: String
      let downloadable: Bool?
      enum CodingKeys: String, CodingKey {
        case tag = ".tag"
        case path = "path_display"
        case name, id, size
        case revision = "rev"
        case hash = "content_hash"
        case downloadable = "is_downloadable"
      }
    }
    guard let meta = try? JSONDecoder().decode(Metadata.self, from: data),
      meta.tag == "file" || (!listing && meta.tag == nil), meta.downloadable != false,
      meta.path.utf8.elementsEqual(path.utf8),
      meta.name.utf8.elementsEqual(name.utf8),
      meta.id.hasPrefix("id:"), (4...256).contains(meta.id.utf8.count),
      meta.id.utf8.allSatisfy({ (33...126).contains($0) }),
      meta.size >= 0, !meta.hash.isEmpty
    else { throw DropboxHTTP.changed }
    let version = try DropboxVersion(revision: meta.revision, contentHash: meta.hash)
    guard meta.size == size, meta.hash == hash else { return nil }
    return Receipt(id: meta.id, version: version)
  }
}
