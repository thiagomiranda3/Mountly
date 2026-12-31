import CryptoKit
import Foundation

/// A single-use upload is built from the reviewed source. Neither a receipt nor
/// a recovery record has the source bytes or a writable session identifier.
struct DropboxAddition: Sendable {
  let target: DropboxCopyTarget
  private let blocks: Data?
  private static let partSize: Int64 = 16 << 20

  init(_ proposed: String, source: CloudCopySource, folder: DropboxCopyFolder? = nil) throws {
    target = try DropboxCopyTarget(proposed, source: source, folder: folder)
    blocks = source.dropboxBlocks
    if source.size > CloudCopySource.dropboxDirectLimit {
      let count = (source.size + (4 << 20) - 1) / (4 << 20)
      guard let blocks, blocks.count == count * 32,
        Data(SHA256.hash(data: blocks)) == target.contentHash
      else { throw CloudCopySource.changed }
    } else if blocks != nil {
      throw CloudCopySource.changed
    }
  }

  struct Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let route: DropboxAPI.Route
    let header: String
    let range: Range<Int64>
    var description: String { "Dropbox upload" }
    var debugDescription: String { description }

    fileprivate init(_ route: DropboxAPI.Route, _ arguments: some Encodable, _ range: Range<Int64>)
      throws
    {
      self.route = route
      self.range = range
      let encoder = JSONEncoder()
      encoder.keyEncodingStrategy = .convertToSnakeCase
      let json = try encoder.encode(arguments)
      // Dropbox-API-Arg is a JSON header, including UTF-16 surrogate pairs.
      var ascii = ""
      for unit in String(decoding: json, as: UTF8.self).utf16 {
        if (32...126).contains(unit) {
          ascii.append(Character(UnicodeScalar(UInt8(unit))))
        } else {
          ascii += String(format: "\\u%04x", unit)
        }
      }
      header = ascii
    }
  }

  private struct Commit: Encodable {
    let path: String
    let contentHash: String?
    let mode = "add"
    let autorename = false
    let strictConflict = true
  }
  private struct Cursor: Encodable {
    let sessionID: String
    let offset: Int64
  }
  private struct Start: Encodable {
    let contentHash: String
    let close = false
  }
  private struct Append: Encodable {
    let cursor: Cursor
    let contentHash: String
    let close: Bool
  }
  private struct Finish: Encodable {
    let cursor: Cursor
    let commit: Commit
  }

  // No destination path goes over the wire in a session data request.
  // Only return the final, create-only request to the caller, who must
  // persist the intent and revalidate the source before submitting it.
  func prepare(
    snapshot: UploadSnapshot, via http: DropboxHTTP, bearer: String,
    check: () throws -> Void
  ) throws -> Request {
    guard snapshot.size == target.size else { throw CloudCopySource.changed }
    guard let blocks else {
      let direct = Commit(path: target.remotePath, contentHash: target.hash)
      return try Request(.upload, direct, 0..<target.size)
    }

    var session: String?
    var offset: Int64 = 0
    while offset < target.size {
      try check()
      let end = min(target.size, offset + Self.partSize)
      let first = Int(offset / (4 << 20)) * 32
      let after = min(blocks.count, first + Int(Self.partSize / (4 << 20)) * 32)
      let hash = DropboxDigest.hex(Data(SHA256.hash(data: blocks[first..<after])))
      if let session {
        let part = Append(
          cursor: Cursor(sessionID: session, offset: offset), contentHash: hash,
          close: end == target.size)
        let request = try Request(.append, part, offset..<end)
        let reply = try http.post(request, snapshot: snapshot, bearer: bearer)
        guard (try? JSONDecoder().decode(Null.self, from: reply)) != nil
        else { throw DropboxHTTP.invalid }
      } else {
        struct Started: Decodable {
          let sessionID: String
          enum CodingKeys: String, CodingKey { case sessionID = "session_id" }
        }
        let request = try Request(.start, Start(contentHash: hash), offset..<end)
        let reply = try http.post(request, snapshot: snapshot, bearer: bearer)
        guard let value = try? JSONDecoder().decode(Started.self, from: reply).sessionID,
          (1...1024).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw DropboxHTTP.invalid }
        session = value
      }
      offset = end
    }
    guard let session else { throw DropboxHTTP.invalid }
    let finish = Finish(
      cursor: Cursor(sessionID: session, offset: target.size),
      commit: Commit(path: target.remotePath, contentHash: nil))
    return try Request(.finish, finish, 0..<0)
  }

  private struct Null: Decodable {
    init(from decoder: Decoder) throws {
      guard try decoder.singleValueContainer().decodeNil() else { throw DropboxHTTP.invalid }
    }
  }
}
