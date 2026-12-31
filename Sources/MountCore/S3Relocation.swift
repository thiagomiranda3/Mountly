import CryptoKit
import Foundation

/// Bind approval to one immutable revision, including tags that can
/// change in place without changing either the version ID or the ETag.
/// Keep metadata and opaque version IDs out of the receipt.
struct S3RenameRevision {
  let version: String
  let attributes: S3Metadata
  var identity: Data {
    Data(
      SHA256.hash(data: Data(([version] + attributes.writeHeaders).joined(separator: "\0").utf8)))
  }
}

/// One synchronous operation on the writer's queue. A later HEAD
/// cannot identify the version that accepted our conditional publication.
final class S3Relocation {
  let original: S3RenameRevision
  private let source: String
  private let destination: String
  private let entry: Entry
  private var published: String?

  init(_ source: String, entry: Entry, to destination: String, original: S3RenameRevision) {
    self.source = source
    self.entry = entry
    self.destination = destination
    self.original = original
  }

  func matches(_ path: String, entry: Entry, destination target: String) -> Bool {
    published == nil && self.entry == entry && source.utf8.elementsEqual(path.utf8)
      && destination.utf8.elementsEqual(target.utf8) && !original.version.isEmpty
      && original.version != "null"
  }

  func recordPublication(_ handle: OpaquePointer) throws {
    guard published == nil else { throw S3MoveRecovery.unconfirmed }
    published = try S3Metadata.publishedVersion(handle)
  }

  func confirmCopy(_ copy: Entry, on remote: Remote) throws {
    guard let published, destination.remoteName?.utf8.elementsEqual(copy.name.utf8) == true
    else { throw S3MoveRecovery.unconfirmed }
    var current: String?
    let attributes = try remote.s3Metadata(
      remote.p.url(destination), matching: copy.etag, onVersion: { current = $0 })
    guard attributes == original.attributes,
      current?.utf8.elementsEqual(published.utf8) == true
    else { throw S3MoveRecovery.unconfirmed }
  }

  /// Tags can change in place without a new version or ETag. After
  /// deletion, address the original by its version ID under the marker.
  func confirmSource(on remote: Remote, underMarker: Bool = false) throws {
    var current: String?
    let attributes = try remote.s3Metadata(
      remote.p.url(source), matching: entry.etag,
      historical: underMarker ? original.version : nil, onVersion: { current = $0 })
    guard attributes == original.attributes,
      current?.utf8.elementsEqual(original.version.utf8) == true
    else {
      if underMarker { throw S3Removal.conflict }
      throw S3MoveRecovery.unconfirmed
    }
  }
}

extension Remote {
  func relocationRevision(
    _ path: String, entry: Entry, reading session: Storage.ReadSession? = nil,
    check: () throws -> Void
  ) throws -> S3RenameRevision {
    try check()
    var version: String?
    let attributes = try s3Metadata(
      p.url(path), matching: entry.etag, reading: session, onVersion: { version = $0 })
    guard let version, !version.isEmpty, version != "null" else { throw S3Removal.unavailable }
    try removalHistory(
      path, entry: entry, version: version, tag: entry.etag, requireVersion: true, check: check)
    try check()
    return S3RenameRevision(version: version, attributes: attributes)
  }
}
