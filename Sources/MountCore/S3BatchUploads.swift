import Foundation

extension S3BatchRecord {
  /// A sequential writer durably acknowledges each object before starting
  /// the next. Only the first unacknowledged item can be in flight.
  package var multipartCandidate: String? {
    Self.multipartCandidate(items, confirmed: confirmed)
  }

  static func multipartCandidate(_ rows: [Item], confirmed: Int) -> String? {
    guard rows.indices.contains(confirmed), !rows[confirmed].marker,
      rows[confirmed].bytes >= Remote.multipartThreshold
    else { return nil }
    return rows[confirmed].key
  }

  @concurrent package func pendingUploads(on storage: Storage, session: Storage.Session)
    async throws -> S3BatchUploads
  {
    try Task.checkCancellation()
    try storage.checkSession(session)
    let profile = storage.profile
    guard profile.kind == .s3, profile.id == header.profile,
      profile.recoveryTarget(header.prefix) == header.target, let key = multipartCandidate
    else { throw Self.mismatched }
    var query = S3BatchUploads.Lookup(key: key)
    repeat {
      try Task.checkCancellation()
      let page = try await storage.batchUploads(key, after: query.cursor, session: session)
      try query.accept(page)
    } while query.cursor != nil
    try Task.checkCancellation()
    try storage.checkSession(session)
    return S3BatchUploads(path: key, attempts: query.matches, session: session)
  }
}

/// The batch doesn't establish ownership of an upload ID. Never expose
/// a journal handle or abort operation through this read-only query.
package struct S3BatchUploads: Sendable {
  package struct Attempt: Identifiable, Sendable {
    package let id = UUID()
    fileprivate let upload: IncompleteUpload
    package var started: Date { upload.started }
    package var suffix: String { String(upload.id.suffix(12)) }
  }
  package struct Total: Equatable, Sendable {
    package let count: Int
    package let bytes: Int64
  }

  package let path: String
  package let attempts: [Attempt]
  fileprivate let session: Storage.Session

  @concurrent package func parts(of id: UUID, on storage: Storage) async throws -> Total {
    try Task.checkCancellation()
    try storage.checkSession(session)
    guard let item = attempts.first(where: { $0.id == id })?.upload,
      item.path.utf8.elementsEqual(path.utf8),
      storage.profile.recoveryTarget(path) == item.target
    else { throw IncompleteUpload.invalid }
    let total = try await storage.batchParts(item, session: session)
    try Task.checkCancellation()
    try storage.checkSession(session)
    return total
  }

  /// ListMultipartUploads accepts a prefix, not an equality filter.
  /// Only return a completed result, including when a sibling page is empty
  /// after filtering. Bound both response count and retained opaque tokens.
  struct Lookup {
    let key: String
    private(set) var cursor: UploadCursor?
    private(set) var matches = [Attempt]()
    private var seen = Set<UploadCursor>()
    private var ids = Set<Data>()
    private var bytes = 0
    private var finished = false

    init(key: String) { self.key = key }

    mutating func accept(_ page: IncompletePage) throws {
      guard !finished, page.uploads.count <= 1000 else { throw IncompleteUpload.invalid }
      for item in page.uploads {
        try Task.checkCancellation()
        guard item.path.utf8.starts(with: key.utf8) else { throw IncompleteUpload.invalid }
        guard item.path.utf8.elementsEqual(key.utf8) else { continue }
        bytes += item.id.utf8.count
        guard !item.id.isEmpty, item.id.utf8.count <= 2048, bytes <= 1 << 20,
          matches.count < 4096, ids.insert(Data(item.id.utf8)).inserted
        else { throw IncompleteUpload.invalid }
        matches.append(Attempt(upload: item))
      }
      if let next = page.next {
        guard !page.uploads.isEmpty, !next.key.isEmpty, next.key.utf8.count <= 1024,
          !next.upload.isEmpty, next.upload.utf8.count <= 2048,
          seen.count < 128, seen.insert(next).inserted
        else { throw IncompleteUpload.invalid }
      }
      cursor = page.next
      finished = cursor == nil
    }
  }
}
