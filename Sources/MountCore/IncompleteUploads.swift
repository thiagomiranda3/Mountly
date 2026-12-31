import Foundation

package struct IncompleteUpload: Sendable, Identifiable, Equatable {
  package let path: String
  package let id: String
  package let started: Date
  let target: String

  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.started == rhs.started && lhs.target == rhs.target
  }
  static var invalid: Failure { Failure(L("Não foi possível conferir o envio multipart."), 409) }
}

package struct UploadReview: Sendable {
  package struct Part: Sendable, Equatable, Identifiable {
    package let id: Int
    package let bytes: Int64
    let tag: String

    package static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.id == rhs.id && lhs.bytes == rhs.bytes && lhs.tag.utf8.elementsEqual(rhs.tag.utf8)
    }
  }
  package enum Origin: Sendable { case active, pending, unknown }
  package let upload: IncompleteUpload
  package let parts: [Part]
  package let origin: Origin
  package var bytes: Int64 { parts.reduce(0) { $0 + $1.bytes } }
  let journal: URL?
  package let session: Storage.Session
}

package struct UploadCursor: Sendable, Hashable {
  let key: String, upload: String

  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.key.utf8.elementsEqual(rhs.key.utf8) && lhs.upload.utf8.elementsEqual(rhs.upload.utf8)
  }
}

package struct IncompletePage: Sendable {
  package let uploads: [IncompleteUpload]
  package let next: UploadCursor?
}

// Keep the association inside the same journal as the only recoverable
// copy. A publisher holds the advisory lock until completion or exit.
struct MultipartRecord: Codable, Equatable {
  let target: String
  let upload: String
  static func lock(_ file: URL) -> ExclusiveLease? {
    let fd = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_EXLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    return ExclusiveLease(fd)
  }
  static func attach(_ profile: Profile, path: String, file: URL, upload: String) throws
    -> ExclusiveLease?
  {
    guard file.lastPathComponent == "upload.data" else { return nil }
    let folder = file.deletingLastPathComponent()
    guard let record = try? PendingUpload(folder: folder), record.matches(profile),
      record.path.utf8.elementsEqual(path.utf8), record.state == "uploading"
    else { return nil }
    guard let handle = lock(file) else { throw IncompleteUpload.invalid }
    try DiskState.write(
      Self(target: profile.recoveryTarget(path), upload: upload),
      to: folder.appendingPathComponent("multipart.plist"), durable: true, exclusive: true)
    return handle
  }
  static func matches(_ folder: URL, item: IncompleteUpload, profile: Profile) -> Bool {
    guard
      let entry = try? DiskState.read(
        Self.self, from: folder.appendingPathComponent("multipart.plist"),
        allowLegacy: { _ in false }),
      entry.target == item.target, entry.upload.utf8.elementsEqual(item.id.utf8),
      let record = try? PendingUpload(folder: folder), record.matches(profile),
      record.path.utf8.elementsEqual(item.path.utf8)
    else { return false }
    return true
  }
}

extension Remote {
  func incomplete(_ cursor: UploadCursor?, filter: String = "") throws -> IncompletePage {
    let invalid = IncompleteUpload.invalid
    guard p.kind == .s3 else { throw invalid }
    let root = try p.path("")
    let prefix = root.isEmpty ? "" : root + "/"
    guard filter.isEmpty || (try? pathParts(filter).joined(separator: "/")) == filter else {
      throw invalid
    }
    let requested = prefix + filter
    var bucket = p
    bucket.root = ""
    var query = ["max-uploads=40", "prefix=" + escape(requested), "uploads="]
    if let cursor {
      guard cursor.key.utf8.starts(with: requested.utf8) else { throw invalid }
      query += ["key-marker=" + escape(cursor.key), "upload-id-marker=" + escape(cursor.upload)]
    }
    let data = try call(
      bucket.url("", directory: true) + "?" + query.sorted().joined(separator: "&"), listing: true)
    return try MultipartListing.uploads(
      data, profile: p, prefix: prefix, requested: requested, after: cursor)
  }

  func parts(_ item: IncompleteUpload, check: () throws -> Void) throws -> [UploadReview.Part] {
    let invalid = IncompleteUpload.invalid
    guard p.kind == .s3, p.recoveryTarget(item.path) == item.target else { throw invalid }
    let url = try p.url(item.path)
    let key = try p.path(item.path)
    var page = MultipartListing.Parts()
    repeat {
      try check()
      var params = ["uploadId=" + escape(item.id), "max-parts=1000"]
      if page.marker > 0 { params.append("part-number-marker=" + String(page.marker)) }
      let data = try call(url + "?" + params.sorted().joined(separator: "&"), listing: true)
      try page.accept(data, bucket: p.bucket, key: key, upload: item.id)
    } while !page.finished
    return page.records
  }
  func reviewParts(
    _ item: IncompleteUpload, journals: [URL], session: Storage.Session, check: () throws -> Void
  ) throws
    -> UploadReview
  {
    let parts = try parts(item, check: check)
    for folder in journals where MultipartRecord.matches(folder, item: item, profile: p) {
      let handle = MultipartRecord.lock(folder.appendingPathComponent("upload.data"))
      defer { handle?.finish() }
      return UploadReview(
        upload: item, parts: parts, origin: handle == nil ? .active : .pending, journal: folder,
        session: session)
    }
    return UploadReview(
      upload: item, parts: parts, origin: .unknown, journal: nil, session: session)
  }
  func abortReviewed(_ review: UploadReview, check: () throws -> Void) throws {
    let item = review.upload
    guard p.canWrite, review.origin == .pending, let folder = review.journal,
      let handle = MultipartRecord.lock(folder.appendingPathComponent("upload.data"))
    else { throw IncompleteUpload.invalid }
    defer { handle.finish() }
    try check()
    guard MultipartRecord.matches(folder, item: item, profile: p),
      try PendingUpload(folder: folder).hasVerifiedPayload(),
      try parts(item, check: check) == review.parts,
      MultipartRecord.matches(folder, item: item, profile: p)
    else { throw IncompleteUpload.invalid }
    let url = try p.url(item.path) + "?uploadId=" + escape(item.id)
    try check()
    try call(url, method: "DELETE")
    try check()
    do {
      _ = try parts(item, check: check)
    } catch let failure as Failure where failure.status == 404 {
      try check()
      return
    }
    throw IncompleteUpload.invalid
  }
}
