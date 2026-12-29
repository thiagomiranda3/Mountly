import Foundation

package struct IncompleteUpload: Sendable, Identifiable, Equatable {
  package let path: String
  package let id: String
  package let started: Date
  let target: String
  static var invalid: Failure { Failure(L("Não foi possível conferir o envio multipart."), 409) }
}

package struct UploadReview: Sendable {
  package struct Part: Sendable, Equatable, Identifiable {
    package let id: Int
    package let bytes: Int64
    let tag: String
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
    guard let top = try Listing.document(data).rootElement(),
      top.localName == "ListMultipartUploadsResult", Listing.value(top, "Bucket") == p.bucket,
      Listing.children(top, "IsTruncated").count == 1
    else { throw invalid }
    var items = [IncompleteUpload]()
    let iso = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var seen = Set<String>()
    for item in Listing.children(top, "Upload") {
      let key = Listing.value(item, "Key")
      let id = Listing.value(item, "UploadId")
      let stamp = Listing.value(item, "Initiated")
      guard key.utf8.starts(with: requested.utf8), !id.isEmpty, id.utf8.count <= 2048,
        seen.insert(id).inserted, items.count < 1000,
        let date = fractional.date(from: stamp) ?? iso.date(from: stamp)
      else { throw invalid }
      let path = String(decoding: key.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
      guard !path.isEmpty, try p.path(path).utf8.elementsEqual(key.utf8) else { throw invalid }
      items.append(
        IncompleteUpload(path: path, id: id, started: date, target: p.recoveryTarget(path)))
    }
    var next: UploadCursor?
    switch Listing.value(top, "IsTruncated") {
    case "false": break
    case "true":
      let key = Listing.value(top, "NextKeyMarker")
      let id = Listing.value(top, "NextUploadIdMarker")
      guard !items.isEmpty, !key.isEmpty, key.utf8.starts(with: requested.utf8), !id.isEmpty else {
        throw invalid
      }
      next = UploadCursor(key: key, upload: id)
      guard next != cursor else { throw invalid }
    default: throw invalid
    }
    return IncompletePage(uploads: items, next: next)
  }

  func parts(_ item: IncompleteUpload, check: () throws -> Void) throws -> [UploadReview.Part] {
    let invalid = IncompleteUpload.invalid
    guard p.kind == .s3, p.recoveryTarget(item.path) == item.target else { throw invalid }
    let url = try p.url(item.path)
    var result = [UploadReview.Part]()
    var marker = 0
    while true {
      try check()
      var params = ["uploadId=" + escape(item.id), "max-parts=1000"]
      if marker > 0 { params.append("part-number-marker=" + String(marker)) }
      let data = try call(url + "?" + params.sorted().joined(separator: "&"), listing: true)
      guard let top = try Listing.document(data).rootElement(), top.localName == "ListPartsResult",
        Listing.value(top, "Bucket") == p.bucket,
        try p.path(item.path).utf8.elementsEqual(Listing.value(top, "Key").utf8),
        Listing.value(top, "UploadId").utf8.elementsEqual(item.id.utf8),
        Listing.children(top, "IsTruncated").count == 1
      else { throw invalid }
      for part in Listing.children(top, "Part") {
        let tag = Listing.value(part, "ETag")
        guard let number = Int(Listing.value(part, "PartNumber")), number > (result.last?.id ?? 0),
          number <= 10000,
          let bytes = Int64(Listing.value(part, "Size")), (0...(5 << 30)).contains(bytes),
          !tag.isEmpty
        else { throw invalid }
        result.append(.init(id: number, bytes: bytes, tag: tag))
      }
      let status = Listing.value(top, "IsTruncated")
      if status == "false" { return result }
      guard status == "true", let next = Int(Listing.value(top, "NextPartNumberMarker")),
        next > marker, next == result.last?.id
      else { throw invalid }
      marker = next
    }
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
