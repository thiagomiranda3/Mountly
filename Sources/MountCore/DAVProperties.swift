import Foundation

/// One PROPFIND response. The URL follows the exact requested spelling
/// (including page aliases), while display names follow the remote entry.
struct DAVProperties {
  private let requested: String
  private let folder: String
  private let date: DateFormatter
  private let native: Bool
  private var lastTime: (value: Date, fields: String)?

  init(route: String, path: String, date: DateFormatter, native: Bool) {
    requested = route + "/" + path.remoteParts.map(escape).joined(separator: "/")
    folder = path.isEmpty ? requested : requested + "/"
    self.date = date
    self.native = native
  }

  mutating func appendRequested(_ entry: Entry, to xml: inout String) {
    xml += "<D:response><D:href>"
    xml += entry.directory ? folder : requested
    appendFields(entry, to: &xml)
  }

  mutating func appendChild(_ entry: Entry, to xml: inout String) {
    xml += "<D:response><D:href>"
    xml += folder
    xml += escape(entry.name)
    if entry.directory { xml += "/" }
    appendFields(entry, to: &xml)
  }

  private mutating func appendFields(_ entry: Entry, to xml: inout String) {
    xml += "</D:href><D:propstat><D:prop><D:resourcetype>"
    if entry.directory { xml += "<D:collection/>" }
    xml += "</D:resourcetype>"
    if !entry.directory { xml += "<D:getcontentlength>\(entry.size)</D:getcontentlength>" }
    if !entry.etag.isEmpty, let tag = Self.text(entry.etag) {
      xml += "<D:getetag>\(tag)</D:getetag>"
    }
    if lastTime?.value != entry.modified {
      // Finder persists a zero birth time even on local copies if WebDAVFS
      // receives none. Project only a known modification time, never change
      // the remote version. Retain just one pair per listing, across chunks.
      let birth =
        native && entry.modified.timeIntervalSince1970 > 0 && entry.modified < .distantFuture
        ? "<D:creationdate>\(entry.modified.ISO8601Format())</D:creationdate>" : ""
      lastTime = (
        entry.modified,
        birth + "<D:getlastmodified>\(date.string(from: entry.modified))</D:getlastmodified>"
      )
    }
    if let lastTime { xml += lastTime.fields }
    if let display = Self.text(entry.name) {
      xml += "<D:displayname>\(display)</D:displayname>"
    }
    xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
  }

  /// XML delimiters are scalars, even when a combining mark is part of
  /// the same Character. Keep exact text through XML line normalization.
  /// Omit an unrepresentable property instead of forging a new ETag or
  /// invalidating the entire folder. The percent-encoded href is intact.
  static func text(_ value: String) -> String? {
    guard
      value.utf8.contains(where: {
        $0 < 32 || $0 == 38 || $0 == 60 || $0 == 62 || $0 == 0xEF
      })
    else { return value }
    var result = ""
    result.reserveCapacity(value.utf8.count)
    for scalar in value.unicodeScalars {
      switch scalar.value {
      case 38: result += "&amp;"
      case 60: result += "&lt;"
      case 62: result += "&gt;"
      case 13: result += "&#13;"
      case 0...8, 11, 12, 14...31, 0xFFFE, 0xFFFF: return nil
      default: result.unicodeScalars.append(scalar)
      }
    }
    return result
  }
}
