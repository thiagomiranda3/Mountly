import CMount
import Foundation

/// A point query can confirm only one known file. It must never populate
/// an authoritative directory or establish that a sibling is absent.
enum CatalogItem: Error {
  case unsupported

  static var changed: Failure {
    Failure(L("Arquivo modificado. Remonte o disco local."), 412)
  }

  static func ftpList(_ name: String) -> String? {
    // LIST is a command, not a URL. Avoid switches, globs, escapes and any
    // character a server might interpret as a separator or an argument.
    guard validComponent(name), !name.hasPrefix("-"),
      name.utf8.allSatisfy({ byte in
        switch byte {
        case 45, 46, 48...57, 65...90, 95, 97...122: true
        default: false
        }
      })
    else { return nil }
    return "LIST " + name
  }

  static func confirm(_ items: [Entry], expected: Entry) throws {
    guard items.count == 1, let actual = items.first, !actual.directory,
      actual.matchesExactly(expected)
    else { throw changed }
  }

  static func confirmSSH(_ expected: Entry, size: Int64, modified: Int64) throws {
    guard !expected.directory, size >= 0, modified >= 0, modified <= Int64(UInt32.max)
    else { throw unsupported }
    guard size == expected.size else { throw changed }
    guard let time = Int64(exactly: expected.modified.timeIntervalSince1970), time > 0 else {
      throw unsupported
    }
    // Only use an exact match at the minute precision of a recent SFTP
    // longname. A day-only entry or a server in another time zone must
    // still pass the full directory comparison.
    guard time / 60 == modified / 60 else { throw unsupported }
  }
}

extension Remote {
  /// A nil result means the server explicitly rejected the method. Neither
  /// 404 nor a malformed, oversized or interrupted reply can mean absence.
  func davFileIfSupported(
    _ path: String, matching expected: Entry? = nil, lock: DAVLockReader? = nil
  ) throws -> Entry? {
    guard p.kind == .dav, let name = path.remoteName else { throw CatalogItem.changed }
    let folder = parent(path)
    guard let base = URL(string: try p.url(folder, directory: true)) else {
      throw CatalogItem.changed
    }
    var headers = ["Depth: 0"]
    if let expected, expected.versioned { headers.append("If-Match: " + expected.etag) }
    let data: Data
    do {
      data = try call(
        p.url(path), method: "PROPFIND", headers: headers, listing: true, catalogItem: true,
        checkLock: lock != nil)
    } catch let error as Failure where [405, 501].contains(error.status) {
      return nil
    }
    let parser = DAVListing(
      base: base, folder: folder, remaining: 1, query: .item(name), lock: lock)
    let items = try parser.parse(data)
    guard items.count == 1, let actual = items.first, !actual.directory,
      actual.name.utf8.elementsEqual(name.utf8), expected?.matchesExactly(actual) != false
    else { throw CatalogItem.changed }
    return actual
  }

  func confirmCatalogFile(_ path: String, expected: Entry) throws -> Int64? {
    guard p.usesLargeCatalog, !expected.directory,
      let name = try pathParts(path).last, name.utf8.elementsEqual(expected.name.utf8)
    else { throw CatalogItem.unsupported }
    switch p.kind {
    case .ftp, .ftps, .implicitFTPS:
      let folder = parent(path)
      let base = try p.url(folder, directory: true)
      guard let command = CatalogItem.ftpList(name) else { throw CatalogItem.unsupported }
      let data = try call(base, method: command, listing: true, catalogItem: true)
      let rows = try Listing.unix(data, in: folder, clock: p.listingClock())
      if rows.count > 1 { throw CatalogItem.unsupported }
      try CatalogItem.confirm(rows, expected: expected)
    case .dav:
      guard try davFileIfSupported(path, matching: expected) != nil else {
        throw CatalogItem.unsupported
      }
    case .sftp:
      try call(p.url(path), method: "HEAD", catalogItem: true)
      var length: Int64 = -1
      var modified: Int64 = -1
      guard let handle, channel_file_details(handle, &length, &modified) == 1
      else { throw CatalogItem.unsupported }
      try CatalogItem.confirmSSH(expected, size: length, modified: modified)
      return modified
    default: throw CatalogItem.unsupported
    }
    return nil
  }
}
