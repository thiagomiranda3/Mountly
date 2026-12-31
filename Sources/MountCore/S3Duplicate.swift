import Foundation

extension Remote {
  /// Stream a single pinned response through the bounded proof reader. Never
  /// assemble an object in memory or use cached blocks for a receipt.
  func batchS3Digest(
    _ path: String, _ entry: Entry, retaining: DigestCopy? = nil, check: () throws -> Void
  ) throws -> Data {
    guard p.kind == .s3, readSession != nil, BatchNameFolder.eligible(entry),
      BatchNameFolder.canDuplicate(entry),
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true
    else { throw BatchNameFolder.unavailable }
    try check()
    if entry.size == 0 { return try digestEmptyWebFile(path, entry: entry, check: check) }
    return try streamDigest(path, entry: entry, retaining: retaining, check: check)
  }
}
