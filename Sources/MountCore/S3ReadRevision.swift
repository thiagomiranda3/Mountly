import Foundation

/// A short native resume can reuse a verified file only when the original
/// complete GET and a new HEAD identify the very same version of the exact
/// S3 key. Never infer this from a listing, a bare ETag or a timestamp.
struct S3ReadRevision: Sendable, Equatable {
  static let sizes: ClosedRange<Int64> = (2 << 20)...(16 << 20)
  private let key: Data
  private let version: Data

  init?(path: String, entry: Entry, fields: [String: String]) {
    guard !entry.directory, entry.versioned, Self.sizes.contains(entry.size),
      path.remoteName?.utf8.elementsEqual(entry.name.utf8) == true,
      let id = fields["x-amz-version-id"], id.lowercased() != "null",
      (1...1024).contains(id.utf8.count), id.utf8.allSatisfy({ (33...126).contains($0) }),
      fields["x-amz-delete-marker"] == nil, fields["x-amz-restore"] == nil,
      fields["etag"]?.utf8.elementsEqual(entry.etag.utf8) == true,
      fields["content-length"] == String(entry.size),
      fields["last-modified"] == httpDateFormatter().string(from: entry.modified)
    else { return nil }
    key = Data(path.utf8)
    version = Data(id.utf8)
  }

  static func completeGET(
    _ remote: Remote, path: String, entry: Entry, range: Range<Int64>
  ) -> Self? {
    guard remote.p.kind == .s3, !remote.p.usesLocalDisk,
      sizes.contains(entry.size), range == 0..<entry.size,
      let handle = remote.handle,
      let fields = try? S3Metadata.response(handle, expected: entry.etag, inspectOnly: true)
    else { return nil }
    return Self(path: path, entry: entry, fields: fields)
  }
}
