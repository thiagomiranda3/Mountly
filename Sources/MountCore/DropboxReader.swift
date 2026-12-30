import Foundation
import Synchronization

protocol CloudReader: Sendable {
  func list(_ path: String, remaining: Int?, session: Storage.ReadSession?) throws -> [Entry]
  func read(_ path: String, entry: Entry, at: Int64, count: Int, session: Storage.ReadSession?)
    throws -> Data
  func stream(_ path: String, entry: Entry, range: Range<Int64>, to: ReadPipe) throws
}

extension Rclone: CloudReader {
  func list(_ path: String, remaining: Int?, session: Storage.ReadSession?) throws -> [Entry] {
    try session?.check()
    return try list(path, remaining: remaining)
  }
  func read(_ path: String, entry: Entry, at: Int64, count: Int, session: Storage.ReadSession?)
    throws -> Data
  {
    try session?.check()
    return try read(path, at: at, count: count)
  }
  func stream(_ path: String, entry: Entry, range: Range<Int64>, to pipe: ReadPipe) throws {
    try stream(path, range: range, to: pipe)
  }
}

/// Bounded RPC pages share the volume's serial transport until idle. A
/// streaming reader owns another channel and never holds up browsing.
final class DropboxReader: CloudReader {
  private let profile: Profile
  private let access: DropboxAccess
  private let serial = Mutex<DropboxHTTP?>(nil)

  init(_ account: Account) throws {
    try account.profile.validate()
    _ = try account.checkedConfiguration()
    guard let access = account.dropboxAccess else { throw CloudIdentity.unverified }
    self.access = access
    profile = account.profile
  }

  private func withChannel<T: Sendable>(
    _ session: Storage.ReadSession?, _ body: @Sendable (DropboxHTTP) throws -> T
  ) throws -> T {
    try serial.withLock { slot in
      if slot == nil { slot = try DropboxHTTP(access.api, bandwidth: profile.bandwidth) }
      guard let http = slot else { throw DropboxHTTP.failed }
      do { return try http.withSession(session, body) } catch {
        slot = nil
        throw error
      }
    }
  }

  func list(_ path: String, remaining: Int?, session: Storage.ReadSession?) throws -> [Entry] {
    let root = try profile.path(path)
    return try withChannel(session) { http in
      var catalog = DropboxCatalog(path: path, remaining: remaining)
      var args = try JSONEncoder().encode(
        DropboxCatalog.Query(path: root.isEmpty ? "" : "/" + root))
      var route = DropboxAPI.Route.list
      while true {
        try http.check()
        let data = try access.authorized(http) { try http.get(route, bearer: $0, body: args) }
        guard let next = try catalog.append(data) else {
          try http.check()
          return try Listing.checked(catalog.entries, in: path)
        }
        args = try JSONEncoder().encode(["cursor": next])
        route = .next
      }
    }
  }

  func read(_ path: String, entry: Entry, at: Int64, count: Int, session: Storage.ReadSession?)
    throws -> Data
  {
    guard at >= 0, count >= 0, entry.size >= Int64(count), at <= entry.size - Int64(count) else {
      throw DropboxHTTP.invalid
    }
    if count == 0 { return Data() }
    return try withChannel(session) { http in
      try access.authorized(http) {
        try http.download(entry, range: at..<(at + Int64(count)), bearer: $0)
      }
    }
  }

  func stream(_ path: String, entry: Entry, range: Range<Int64>, to pipe: ReadPipe) throws {
    let http = try DropboxHTTP(access.api, pipe: pipe, bandwidth: profile.bandwidth)
    _ = try access.authorized(http) { try http.download(entry, range: range, bearer: $0) }
  }
}

struct DropboxCatalog {
  struct Query: Encodable {
    let path: String
    let limit = 1000
    let recursive = false
    let includeNonDownloadableFiles = false
    enum CodingKeys: String, CodingKey {
      case path, limit, recursive
      case includeNonDownloadableFiles = "include_non_downloadable_files"
    }
  }

  private struct Page: Decodable {
    let entries: [Item]
    let cursor: String
    let hasMore: Bool
  }

  private struct Item: Decodable {
    let tag: String, name: String
    let size: Int64?
    let rev: String?
    let contentHash: String?
    let serverModified: String?
    let isDownloadable: Bool?
    enum CodingKeys: String, CodingKey {
      case tag = ".tag"
      case name, size, rev, contentHash, serverModified, isDownloadable
    }
  }

  private let path: String
  private let remaining: Int?
  private let decoder: JSONDecoder
  private let date = Date.ISO8601FormatStyle()
  private var cursors = Set<String>()
  private(set) var entries: [Entry] = []

  init(path: String, remaining: Int?) {
    self.path = path
    self.remaining = remaining
    decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
  }

  /// Never return the successful prefix of a listing. A changing catalog,
  /// an inaccessible item, or an unknown page is not an empty directory.
  mutating func append(_ data: Data) throws -> String? {
    try Task.checkCancellation()
    guard data.count <= DropboxAPI.Route.list.limit,
      let page = try? decoder.decode(Page.self, from: data),
      !page.cursor.isEmpty, page.cursor.utf8.count <= 16384
    else { throw DropboxHTTP.invalid }
    if page.hasMore {
      guard cursors.count < 2048, cursors.insert(page.cursor).inserted else {
        throw Failure(L("Página repetida."))
      }
    }
    for row in page.entries {
      try Task.checkCancellation()
      try Listing.checkCapacity(entries.count, in: path, remaining: remaining)
      guard entries.count < 150_000 else {
        throw Compatibility.failure(
          L("Limite de 150.000 itens por pasta do Dropbox."), at: path, network: false)
      }
      switch row.tag {
      case "folder":
        entries.append(Entry(name: row.name, directory: true))
      case "file":
        guard row.isDownloadable != false, let size = row.size, size >= 0,
          let modified = row.serverModified, let parsed = try? date.parse(modified),
          let revision = row.rev
        else { throw DropboxHTTP.invalid }
        let version = try DropboxVersion(revision: revision, contentHash: row.contentHash)
        entries.append(Entry(name: row.name, size: size, modified: parsed, etag: version.validator))
      default: throw DropboxHTTP.invalid
      }
    }
    return page.hasMore ? page.cursor : nil
  }
}
