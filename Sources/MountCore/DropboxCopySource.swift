import Foundation

/// A reviewed local file. Retain an open descriptor while the user is at
/// the browser, not an additional copy of the file or a writable token.
package struct DropboxCopySource: Sendable {
  static let limit: Int64 = 150 << 20
  private let local: EditSession.RetainedCopy
  private let entry: Entry
  private let resolved: URL
  private let fingerprint: Data
  let hash: String
  package var name: String { entry.name }
  package var size: Int64 { entry.size }
  package let metadata: MacMetadata

  package static func select(_ url: URL) async throws -> Self {
    let folder = try await LocalCopyFolder.inspect(url.deletingLastPathComponent())
    let file = try await EditSession.RetainedCopy.select(url, in: folder)
    return try await RecoveryIO.readCopy(on: RecoveryIO.files) {
      try file.validate()
      guard (0...limit).contains(file.bytes) else { throw tooLarge }
      try MacMetadata.checkDocument(url, folder: false)
      let metadata = try MacMetadata.inspect(url)
      guard !metadata.contains(.resourceFork) else {
        throw Failure(
          L("Este arquivo contém recursos do Mac. Comprima-o no Finder e selecione o arquivo ZIP."))
      }
      let handle = try file.independentReader()
      let stamp = try CopyStamp(handle.fileDescriptor)
      // A panel may return /var instead of /private/var. Resolve the
      // parent once while retaining the selected descriptor. The snapshot
      // then refuses any replacement link in that canonical path.
      let parent = url.deletingLastPathComponent()
      guard let raw = realpath(parent.path, nil) else { throw changed }
      defer { free(raw) }
      let exact = URL(fileURLWithFileSystemRepresentation: raw, isDirectory: true, relativeTo: nil)
      let resolved = exact.appendingPathComponent(url.lastPathComponent, isDirectory: false)
      guard try CopyStamp(at: resolved.path) == stamp else { throw changed }
      let review = try ComparisonFolder.localEntry(resolved)
      guard !review.directory, review.size == file.bytes else { throw changed }
      var digest = DropboxDigest()
      let fingerprint = try fileDigest(
        descriptor: handle.fileDescriptor, observing: { digest.append($0) }
      ) {
        try CopyStamp($0) == stamp
      }
      try file.validate()
      return Self(
        local: file, entry: review, resolved: resolved, fingerprint: fingerprint,
        hash: digest.finish(),
        metadata: metadata)
    }
  }

  /// Freeze only after approval. Compare the anonymous file with the
  /// selection, even if another writer preserved the length and date.
  func snapshot() throws -> UploadSnapshot {
    try local.validate()
    let copy = try UploadSnapshot(resolved, reviewed: entry)
    try local.validate()
    guard copy.digest == fingerprint, copy.size == size else { throw Self.changed }
    return copy
  }

  func check() throws { try local.validate() }

  // A manual comparison may follow an arbitrarily long pause on the
  // selection page. Recheck both the original descriptor and its bytes.
  func confirmSelection() throws {
    let handle = try local.independentReader()
    let stamp = try CopyStamp(handle.fileDescriptor)
    let actual = try fileDigest(descriptor: handle.fileDescriptor) {
      try CopyStamp($0) == stamp
    }
    try local.validate()
    guard actual == fingerprint else { throw Self.changed }
  }

  static var changed: Failure {
    Failure(L("O arquivo local mudou. Escolha o arquivo novamente antes de enviar."), 412)
  }

  static var tooLarge: Failure {
    Failure(L("Escolha um arquivo de até 150 MiB para enviar ao Dropbox."), 413)
  }
}

/// The only remote mutation this flow can encode is creating one new
/// file at the root of the chosen Dropbox. Never ask for an alternative
/// path on conflict, even for two files with the same contents.
struct DropboxAddition: Sendable {
  let path: String
  let hash: String
  let size: Int64
  let header: String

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

  init(_ proposed: String, source: DropboxCopySource) throws {
    let path = "/" + (try Self.fileName(proposed))
    struct Arguments: Encodable {
      let path: String
      let contentHash: String
      let mode = "add"
      let autorename = false
      let strictConflict = true
      enum CodingKeys: String, CodingKey {
        case path, mode, autorename
        case contentHash = "content_hash"
        case strictConflict = "strict_conflict"
      }
    }
    let json = try JSONEncoder().encode(Arguments(path: path, contentHash: source.hash))
    // Dropbox-API-Arg is a JSON header, not a URL, including surrogate pairs.
    var ascii = ""
    for unit in String(decoding: json, as: UTF8.self).utf16 {
      if (32...126).contains(unit) {
        ascii.append(Character(UnicodeScalar(UInt8(unit))))
      } else {
        ascii += String(format: "\\u%04x", unit)
      }
    }
    header = ascii
    self.path = path
    hash = source.hash
    size = source.size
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
      meta.name.utf8.elementsEqual(path.dropFirst().utf8),
      meta.id.hasPrefix("id:"), (4...256).contains(meta.id.utf8.count),
      meta.id.utf8.allSatisfy({ (33...126).contains($0) }),
      meta.size >= 0, !meta.hash.isEmpty
    else { throw DropboxHTTP.changed }
    let version = try DropboxVersion(revision: meta.revision, contentHash: meta.hash)
    guard meta.size == size, meta.hash == hash else { return nil }
    return Receipt(id: meta.id, version: version)
  }
}
