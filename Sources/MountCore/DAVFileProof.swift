import CryptoKit
import Foundation

extension Entry {
  /// Some DAV servers omit the quotes in XML. This token is only a
  /// candidate for a conditional GET. Never change the original listing,
  /// treat a weak ETag as strong or publish based on the token alone.
  var davRetentionProbe: Entry? {
    guard !directory, size >= 0 else { return nil }
    if versioned { return self }
    guard (1...254).contains(etag.utf8.count), let tag = try? writeValidator(.dav)
    else { return nil }
    var proposed = self
    proposed.etag = tag
    return proposed
  }

  package var canCheckDAVRetention: Bool { davRetentionProbe != nil }
}

extension Remote {
  /// An empty range normally skips the request. Before moving even a
  /// zero-length DAV file, verify the validator and the empty body.
  func digestDAVFile(
    _ path: String, entry: Entry, retaining: DigestCopy? = nil,
    verifying ranges: [DigestTransfer.RangeProof] = [], check: () throws -> Void
  ) throws -> Data {
    guard p.kind == .dav, entry.versioned, !entry.directory else { throw Storage.deleteBlocked }
    if entry.size != 0 {
      return try digest(path, entry: entry, retaining: retaining, verifying: ranges, check: check)
    }
    guard ranges.isEmpty else { throw FinderVersions.changed }
    return try digestEmptyWebFile(path, entry: entry, check: check)
  }

  /// A zero-byte object still needs an actual conditional GET. Limit the
  /// response even if the server ignores the expected length or validator.
  func digestEmptyWebFile(_ path: String, entry: Entry, check: () throws -> Void) throws -> Data {
    guard p.kind.web, entry.size == 0, entry.versioned, !entry.directory
    else { throw FinderVersions.changed }
    try check()
    try call(
      p.url(path), headers: ["If-Match: " + entry.etag], version: entry.etag,
      expectedResponse: .empty)
    try check()
    return Data(SHA256.hash(data: Data()))
  }

  enum DAVAction: String {
    case copy = "COPY"
    case move = "MOVE"
  }

  /// MOVE and COPY have no safe automatic retry. A fresh channel keeps
  /// libcurl from replaying after a stale keep-alive connection closes.
  /// Caller has checked the source, destination and any local receipt.
  func publishDAVFile(
    _ sourceURL: String, to destinationURL: String, entry: Entry, action: DAVAction,
    check: () throws -> Void
  ) throws {
    guard p.kind == .dav, !entry.directory, entry.versioned else { throw FinderVersions.missing }
    let headers = ["Destination: " + destinationURL, "Overwrite: F", "If-Match: " + entry.etag]
    try check()
    disconnect()
    try check()
    try call(
      sourceURL, method: action.rawValue, headers: headers, expectedResponse: .created)
  }
}
