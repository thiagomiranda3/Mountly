import Foundation

/// Require a stable drive, parent, exact UTF-8 spelling and revision before
/// and after the independent reread. A shared reference is not a file.
struct OneDriveItem: Equatable, Sendable {
  let id: String
  let version: String
  let size: Int64

  init(_ data: Data, named name: String, in directory: OneDriveDirectory) throws {
    struct Parent: Decodable { let id, driveId: String }
    struct Item: Decodable {
      let id, name, eTag: String
      let size: Int64
      let parentReference: Parent
      let file: OneDriveDirectory.Facet
      let folder, package, remoteItem, deleted: OneDriveDirectory.Facet?
    }
    guard let entry = try? JSONDecoder().decode(Item.self, from: data),
      entry.parentReference.driveId == directory.drive, entry.parentReference.id == directory.id,
      entry.name.utf8.elementsEqual(name.utf8), OneDriveDirectory.identifier(entry.id),
      entry.id != directory.id,
      entry.folder == nil, entry.remoteItem == nil, entry.package == nil, entry.deleted == nil,
      entry.size >= 0, (1...512).contains(entry.eTag.utf8.count),
      entry.eTag.utf8.allSatisfy({ 33...126 ~= $0 })
    else { throw OneDriveIssue.invalid }
    id = entry.id
    version = entry.eTag
    size = entry.size
  }
}

struct OneDriveAddition: Sendable, Equatable {
  let directory: OneDriveDirectory
  let name: String
  let size: Int64
  let fingerprint: Data

  init(_ proposed: String, source: CloudCopySource, in directory: OneDriveDirectory) throws {
    guard source.service == .oneDrive else { throw OneDriveIssue.invalid }
    try self.init(proposed, size: source.size, fingerprint: source.fingerprint, in: directory)
  }

  init(_ proposed: String, size: Int64, fingerprint: Data, in directory: OneDriveDirectory) throws {
    guard OneDriveDirectory.accepts(proposed), (1...CloudCopySource.chunkedLimit).contains(size),
      fingerprint.count == 32
    else { throw OneDriveIssue.invalid }
    self.directory = directory
    name = proposed
    self.size = size
    self.fingerprint = fingerprint
  }

  private var path: String { directory.route + ":/" + escape(name) }

  func checkDirectory(_ http: OneDriveHTTP, _ access: OneDriveGrant) throws {
    try access.check()
    // Use the pinned ID, not another lookup that could silently create
    // a second folder after a rename or deletion.
    let current = try http.graph(directory.route, bearer: access.bearer).require()
    guard try OneDriveDirectory(current, drive: directory.drive) == directory else {
      throw OneDriveIssue.invalid
    }
  }

  func lookup(_ http: OneDriveHTTP, _ access: OneDriveGrant) throws -> OneDriveItem? {
    try access.check()
    let response = try http.graph(path, bearer: access.bearer)
    if response.status == 404, response.errorCode == "itemNotFound" { return nil }
    return try OneDriveItem(response.require(), named: name, in: directory)
  }

  func start(_ http: OneDriveHTTP, _ access: OneDriveGrant) throws -> OneDriveLink {
    struct Request: Encodable {
      struct Item: Encodable {
        let name: String
        let conflict = "fail"
        enum CodingKeys: String, CodingKey {
          case name
          case conflict = "@microsoft.graph.conflictBehavior"
        }
      }
      let item: Item
    }
    struct Session: Decodable {
      let uploadUrl: String
      let expirationDateTime: String
      let nextExpectedRanges: [String]?
    }
    let json = try JSONEncoder().encode(Request(item: .init(name: name)))
    try access.check()
    let response = try http.graph(path + ":/createUploadSession", bearer: access.bearer, json: json)
    try Self.checkConflict(response)
    let data = try response.require()
    guard let session = try? JSONDecoder().decode(Session.self, from: data),
      session.nextExpectedRanges == nil || session.nextExpectedRanges == ["0-"],
      let expires = try? Date(session.expirationDateTime, strategy: .iso8601),
      expires > Date()
    else { throw OneDriveIssue.invalid }
    return try OneDriveLink(session.uploadUrl, in: directory)
  }

  static func checkConflict(_ reply: OneDriveHTTP.Reply) throws {
    if reply.status == 409, reply.errorCode == "nameAlreadyExists" {
      throw OneDriveIssue.conflict
    }
  }

  static func checkPart(_ data: Data, next: Int64, total: Int64) throws {
    struct Partial: Decodable {
      let nextExpectedRanges: [String]
    }
    guard next > 0, next < total, next % (320 << 10) == 0,
      let part = try? JSONDecoder().decode(Partial.self, from: data),
      part.nextExpectedRanges == ["\(next)-"] || part.nextExpectedRanges == ["\(next)-\(total-1)"]
    else { throw OneDriveIssue.invalid }
  }

  func compare(_ http: OneDriveHTTP, _ access: OneDriveGrant, receipt: OneDriveItem?) throws
    -> OneDriveCopyPermit.Comparison
  {
    try checkDirectory(http, access)
    guard let before = try lookup(http, access) else { return .absent }
    guard before.size == size else { return .different }
    guard receipt == nil || receipt == before else { return .changed }
    let content = "/drives/" + escape(directory.drive) + "/items/" + escape(before.id) + "/content"
    try access.check()
    let digest = try http.download(content, in: directory, bearer: access.bearer, size: size)
    guard try lookup(http, access) == before else { return .changed }
    try checkDirectory(http, access)
    return digest == fingerprint ? .matches : .different
  }
}
