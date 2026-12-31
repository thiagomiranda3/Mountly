import Foundation

/// Require exactly one simple value for every authoritative field. XMLNode's
/// stringValue alone also accepts concatenated children and duplicate fields.
/// Unknown extensions (such as checksum algorithms) can still be ignored.
enum MultipartListing {
  private static var invalid: Failure { IncompleteUpload.invalid }

  private struct Row {
    private let node: XMLNode

    init(_ node: XMLNode) throws {
      guard node.kind == .element, Listing.children(node, "Error").isEmpty else { throw invalid }
      self.node = node
    }

    init(_ data: Data, root: String, alternate: String? = nil) throws {
      guard let node = try Listing.document(data).rootElement(), let name = node.localName,
        name == root || name == alternate
      else {
        throw invalid
      }
      try self.init(node)
    }

    func children(_ name: String) -> [XMLNode] { Listing.children(node, name) }

    func optional(_ name: String) throws -> String? {
      let fields = children(name)
      guard let field = fields.first else { return nil }
      guard fields.count == 1, field.kind == .element,
        (field.children ?? []).allSatisfy({ $0.kind == .text })
      else { throw invalid }
      return field.stringValue ?? ""
    }

    func value(_ name: String) throws -> String {
      guard let text = try optional(name), !text.isEmpty else { throw invalid }
      return text
    }

    func match(_ name: String, _ expected: String, required: Bool = true) throws {
      if let text = try optional(name) {
        guard text.utf8.elementsEqual(expected.utf8) else { throw invalid }
      } else if required {
        throw invalid
      }
    }

    func truncated() throws -> Bool {
      switch try value("IsTruncated") {
      case "false": return false
      case "true": return true
      default: throw invalid
      }
    }

    func upload() throws -> String {
      let id = try value("UploadId")
      try checkToken(id)
      return id
    }

    func identify(_ bucket: String, _ key: String) throws {
      try match("Bucket", bucket)
      try match("Key", key)
    }
  }

  private static func checkToken(_ text: String) throws {
    guard !text.isEmpty, text.utf8.count <= 2048,
      text.utf8.allSatisfy({ $0 > 32 && $0 != 127 })
    else { throw invalid }
  }

  private static func number(_ text: String) throws -> Int64 {
    guard text.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int64(text)
    else { throw invalid }
    return value
  }

  static func initiated(_ data: Data, bucket: String, key: String) throws -> String {
    // rclone serve s3 1.76.1 omits the Result suffix on initiation only.
    // Both responses must identify the requested target and exactly one upload.
    let row = try Row(
      data, root: "InitiateMultipartUploadResult", alternate: "InitiateMultipartUpload")
    try row.identify(bucket, key)
    return try row.upload()
  }

  static func tag(_ text: String) throws -> String {
    guard (3...1024).contains(text.utf8.count), Entry(name: "", etag: text).versioned,
      !text.utf8.contains(60), !text.utf8.contains(38)
    else { throw invalid }
    return text
  }

  static func copied(_ data: Data) throws -> String {
    try tag(Row(data, root: "CopyPartResult").value("ETag"))
  }

  static func completed(_ data: Data, bucket: String, key: String, upload: String) throws -> String
  {
    let row = try Row(data, root: "CompleteMultipartUploadResult")
    try row.identify(bucket, key)
    try row.match("UploadId", upload, required: false)
    return try tag(row.value("ETag"))
  }

  static func uploads(
    _ data: Data, profile: Profile, prefix: String, requested: String, after cursor: UploadCursor?
  ) throws -> IncompletePage {
    let root = try Row(data, root: "ListMultipartUploadsResult")
    try root.match("Bucket", profile.bucket)
    try root.match("Prefix", requested, required: false)
    try root.match("KeyMarker", cursor?.key ?? "", required: false)
    try root.match("UploadIdMarker", cursor?.upload ?? "", required: false)
    try root.match("EncodingType", "", required: false)
    try root.match("Delimiter", "", required: false)
    let uploads = root.children("Upload")
    guard root.children("CommonPrefixes").isEmpty, uploads.count <= 1000 else { throw invalid }
    if let limit = try root.optional("MaxUploads") {
      guard try number(limit) >= max(1, uploads.count) else { throw invalid }
    }
    let timestamps = S3Timestamps()
    var items = [IncompleteUpload]()
    var seen = Set<String>()
    for row in uploads {
      let item = try Row(row)
      let key = try item.value("Key")
      let id = try item.upload()
      let stamp = try item.value("Initiated")
      guard key.utf8.count <= 1024, key.utf8.starts(with: requested.utf8),
        seen.insert(id).inserted, stamp.utf8.count <= 64
      else { throw invalid }
      let date = timestamps.parse(stamp)
      let path = String(decoding: key.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
      guard date != .distantPast, !path.isEmpty, try profile.path(path).utf8.elementsEqual(key.utf8)
      else { throw invalid }
      items.append(
        IncompleteUpload(path: path, id: id, started: date, target: profile.recoveryTarget(path)))
    }
    let key = try root.optional("NextKeyMarker") ?? ""
    let id = try root.optional("NextUploadIdMarker") ?? ""
    var next: UploadCursor?
    if try root.truncated() {
      try checkToken(id)
      guard !items.isEmpty, !key.isEmpty, key.utf8.count <= 1024,
        key.utf8.starts(with: requested.utf8)
      else { throw invalid }
      next = UploadCursor(key: key, upload: id)
      guard next != cursor else { throw invalid }
    } else if !key.isEmpty || !id.isEmpty {
      throw invalid
    }
    return IncompletePage(uploads: items, next: next)
  }

  struct Parts {
    private(set) var records = [UploadReview.Part]()
    private(set) var marker = 0
    private(set) var finished = false

    mutating func accept(_ data: Data, bucket: String, key: String, upload: String) throws {
      guard !finished else { throw invalid }
      let root = try Row(data, root: "ListPartsResult")
      try root.identify(bucket, key)
      try root.match("UploadId", upload)
      if let echoed = try root.optional("PartNumberMarker"), try number(echoed) != marker {
        throw invalid
      }
      let rows = root.children("Part")
      guard rows.count <= 1000 else { throw invalid }
      if let limit = try root.optional("MaxParts") {
        guard try number(limit) >= max(1, rows.count) else { throw invalid }
      }
      var last = marker
      var page = [UploadReview.Part]()
      page.reserveCapacity(rows.count)
      for row in rows {
        let part = try Row(row)
        let n = try number(part.value("PartNumber"))
        let size = try number(part.value("Size"))
        guard n > last, n <= 10000, size <= 5 << 30 else { throw invalid }
        last = Int(n)
        page.append(.init(id: last, bytes: size, tag: try tag(part.value("ETag"))))
      }
      let next = try root.optional("NextPartNumberMarker").map(number)
      if try root.truncated() {
        guard last > marker, last < 10000, next == Int64(last) else { throw invalid }
        marker = last
      } else {
        // Final pages from MinIO return zero. RustFS and Moto echo
        // the last part number. Neither form schedules another request.
        if let next, next != 0 && next != last { throw invalid }
        finished = true
      }
      records.append(contentsOf: page)
    }
  }
}
