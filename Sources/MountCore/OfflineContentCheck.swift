import Foundation

/// A read-only check against the recorded common version. Never open the
/// editable path. It may contain a newer draft (or have been moved).
struct OfflineContentCheck: Sendable {
  typealias Read =
    @Sendable (
      _ path: String, _ entry: Entry, _ observe: @escaping @Sendable (Int64) -> Void
    ) async throws -> Data

  enum Outcome: Sendable { case equal(Data), different(Data), unstable, notPrepared }

  let archive: URL
  let sealed: Bool
  let estimate: Int64
  let read: Read
  let progress: @Sendable (OfflineVersionReport.Reading) -> Void

  // A WebDAV server can keep its ETag across an in-place edit. Other
  // than a versioned S3 object, compare two independent responses.
  static func reads(_ entry: Entry, kind: Provider) -> Int {
    kind == .s3 && entry.versioned && entry.etag.utf8.count > 2 ? 1 : 2
  }

  func compare(
    _ path: String, entry: Entry, receipt: EditSession.Revision?, passes: Int,
    completed: Int
  ) async throws -> Outcome {
    try Task.checkCancellation()
    guard !entry.directory, entry.size > 0, entry.etag != "unsupported" else {
      throw FolderComparison.changed
    }
    let reference: Data
    if let receipt {
      guard receipt.content.count == 32 else { throw FolderComparison.changed }
      reference = receipt.content
    } else {
      let saved = EditSession.savedFile(archive, path)
      var state = stat()
      if lstat(saved.path, &state) != 0 {
        if errno == ENOENT { return .notPrepared }
        throw Failure(L("Leitura incompleta."))
      }
      reference = try OriginalIntegrity.digest(saved, size: entry.size, sealed: sealed)
    }
    func fetch(_ pass: Int) async throws -> Data {
      try Task.checkCancellation()
      let value = try await read(path, entry) { bytes in
        progress(
          .init(
            path: path, pass: pass, passes: passes, bytes: bytes, size: entry.size,
            completed: completed))
      }
      try Task.checkCancellation()
      guard value.count == 32 else { throw Failure(L("Leitura incompleta.")) }
      return value
    }
    let first = try await fetch(1)
    if passes == 2, try await fetch(2) != first { return .unstable }
    return first == reference ? .equal(first) : .different(first)
  }
}
