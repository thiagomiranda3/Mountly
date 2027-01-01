import Foundation

/// Keep existing fractional dates exactly as stored in old disk indexes.
/// UTC object timestamps at whole-second precision can use the value parser.
final class S3Timestamps {
  private let seconds = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
  private let zero = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
  private lazy var legacy = ISO8601DateFormatter()
  private lazy var fractional: ISO8601DateFormatter = {
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return format
  }()
  private var previous: (String, Date)?
  func parse(_ text: String?) -> Date {
    guard let text, !text.isEmpty else { return .distantPast }
    if let previous, previous.0 == text { return previous.1 }
    let size = text.utf8.count
    let modernUTC = (size == 20 && text.hasSuffix("Z")) || (size == 24 && text.hasSuffix(".000Z"))
    let date: Date
    if modernUTC, text.hasPrefix("20"), text.utf8.dropFirst(17).first ?? 255 < 54,
      let parsed = try? (size == 20 ? seconds : zero).parse(text)
    {
      date = parsed
    } else {
      date = fractional.date(from: text) ?? legacy.date(from: text) ?? .distantPast
    }
    previous = (text, date)
    return date
  }
}

enum Listing {
  static func checked(_ entries: [Entry], in folder: String = "") throws -> [Entry] {
    var names = Set<String>()
    for e in entries {
      guard validComponent(e.name), e.size >= 0 else {
        throw Compatibility.failure(
          L("Nome ou tamanho inválido na listagem."), at: folder.appendingRemote(e.name),
          network: false)
      }
      let inserted = names.insert(e.name)
      if !inserted.inserted {
        throw Compatibility.collision(in: folder, inserted.memberAfterInsert, e.name)
      }
    }
    return entries
  }
  static func checkCapacity(_ count: Int, in folder: String, remaining: Int?) throws {
    if let remaining, count >= remaining {
      throw Compatibility.failure(L("Limite de 200.000 itens no disco."), at: folder)
    }
  }
  /// LIST and the SFTP long name give recent files a time instead of a
  /// year. Anchor the whole listing, including all streamed batches, to
  /// the most recent such date with room for a server in another zone.
  struct UnixClock: Sendable {
    private let calendar: Calendar
    private let horizon: DateComponents
    private static let months = [
      "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6, "jul": 7, "aug": 8,
      "sep": 9, "sept": 9, "oct": 10, "nov": 11, "dec": 12,
    ]
    private static let fields: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute]

    init(now: Date = .now, timeZone: TimeZone = .current) {
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = timeZone
      self.calendar = calendar
      horizon = calendar.dateComponents(Self.fields, from: now.addingTimeInterval(36 * 3600))
    }

    func parse(month name: String, day: Int, value: String) -> Date {
      guard (3...4).contains(name.utf8.count), let month = Self.months[name.lowercased()],
        (1...31).contains(day), (4...5).contains(value.utf8.count),
        value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 58 })
      else {
        return .distantPast
      }
      var hour = 0
      var minute = 0
      let year: Int
      if value.utf8.count == 4, let explicit = Int(value), (1000...9999).contains(explicit) {
        year = explicit
      } else {
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, (1...2).contains(fields[0].utf8.count),
          fields[1].utf8.count == 2, let h = Int(fields[0]), let m = Int(fields[1]),
          (0..<24).contains(h), (0..<60).contains(m),
          let y = horizon.year, let mo = horizon.month, let d = horizon.day,
          let hh = horizon.hour, let mm = horizon.minute
        else { return .distantPast }
        hour = h
        minute = m
        year = (month, day, h, m) > (mo, d, hh, mm) ? y - 1 : y
      }
      let parts = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
      guard let date = calendar.date(from: parts),
        calendar.dateComponents(Self.fields, from: date) == parts
      else { return .distantPast }
      return date
    }
  }

  static func unix(
    _ data: Data, in folder: String = "", remaining: Int? = nil, clock: UnixClock = UnixClock()
  ) throws -> [Entry] {
    guard let text = String(data: data, encoding: .utf8) else {
      throw Failure("Listagem sem UTF-8.")
    }
    var entries = [Entry]()
    var times = [String: Date]()
    var rest = text[...]
    while !rest.isEmpty {
      // LIST can end with a 226 despite a torn data channel. libcurl
      // appends a newline to each SFTP record as well. Ignore neither a
      // short last row nor an unexpected separator inside a filename.
      guard let end = rest.firstIndex(where: \.isNewline),
        rest[end] == "\n" || rest[end] == "\r\n"
      else { throw Failure(L("Listagem incompleta.")) }
      let line = rest[..<end]
      rest = rest[rest.index(after: end)...]
      if line.isEmpty { continue }
      if line.hasPrefix("total ") || line.first == "l" { continue }
      let bad = Failure(L("Formato de listagem incompatível."))
      guard line.first == "d" || line.first == "-" else { throw bad }
      // Some SFTP v3 servers omit the hard-link count. Consume one delimiter
      // after the time and preserve all whitespace belonging to the filename.
      // The leading combining mark of a filename belongs to the name, even
      // though String treats the space and mark as one grapheme.
      let row = line.utf8
      var fields = row.split(maxSplits: 8, whereSeparator: { $0 == 32 || $0 == 9 })
      func field(_ i: Int) -> String { String(decoding: fields[i], as: UTF8.self) }
      if fields.count >= 7 && Int64(field(4)) == nil {
        fields = row.split(maxSplits: 7, whereSeparator: { $0 == 32 || $0 == 9 })
        guard fields.count == 8 else { throw bad }
      } else {
        guard fields.count == 9, Int(field(1)) != nil else { throw bad }
      }
      let i = fields.count - 5
      guard let size = Int64(field(i)), let day = Int(field(i + 2)) else { throw bad }
      let stamp = String(
        decoding: row[fields[i + 1].startIndex..<fields[i + 3].endIndex], as: UTF8.self)
      let start = row.index(after: fields[i + 3].endIndex)
      let name = String(decoding: row[start...], as: UTF8.self)
      if name == "." || name == ".." { continue }
      try checkCapacity(entries.count, in: folder, remaining: remaining)
      let modified: Date
      if let cached = times[stamp] {
        modified = cached
      } else {
        modified = clock.parse(month: field(i + 1), day: day, value: field(i + 3))
        if times.count < 4096 { times[stamp] = modified }
      }
      entries.append(
        Entry(name: name, directory: line.first == "d", size: size, modified: modified))
    }
    return try checked(entries, in: folder)
  }
  static func document(_ data: Data) throws -> XMLDocument {
    guard let text = String(data: data, encoding: .utf8), !text.contains("<!DOCTYPE") else {
      throw Failure(L("XML inválido."))
    }
    return try XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever)
  }
  static func children(_ node: XMLNode, _ key: String) -> [XMLNode] {
    (node.children ?? []).filter { $0.localName == key }
  }
  static func value(_ node: XMLNode, _ key: String) -> String {
    children(node, key).first?.stringValue ?? ""
  }
  static func s3(
    _ data: Data, prefix: String, requirePrefix: Bool = false, token: String = "",
    limit: Int? = nil, flat: Bool = false, exactObject: Bool = false, bucket: String? = nil,
    rejectPrefixMarker: Bool = false
  ) throws -> ([Entry], String) {
    let xml = try document(data)
    guard let top = xml.rootElement(), top.localName == "ListBucketResult" else {
      throw Failure(L("Resposta S3 inválida."))
    }
    var entries = [Entry]()
    let timestamps = S3Timestamps()
    let bad = Failure(L("Listagem incompleta ou ambígua."))
    var fields = [String: String]()
    var contents = [XMLNode](), prefixes = [XMLNode]()
    for field in top.children ?? [] {
      guard let key = field.localName else { continue }
      switch key {
      case "Contents": contents.append(field)
      case "CommonPrefixes": prefixes.append(field)
      case "Name", "KeyCount", "Prefix", "Delimiter", "ContinuationToken", "NextContinuationToken",
        "MaxKeys", "IsTruncated", "EncodingType", "StartAfter":
        guard fields.updateValue(field.stringValue ?? "", forKey: key) == nil else { throw bad }
      default: continue
      }
    }
    // A compatible service may omit echoes. A conflicting echo makes even
    // an empty, well-formed result unsafe to use as evidence of absence.
    if let bucket, let echo = fields["Name"], !bucket.utf8.elementsEqual(echo.utf8) { throw bad }
    let encoding = fields["EncodingType"] ?? ""
    guard encoding.isEmpty || encoding == "url" else { throw bad }
    func decoded(_ value: String) throws -> String {
      if encoding.isEmpty { return value }
      guard let result = value.removingPercentEncoding else { throw bad }
      return result
    }
    if let echo = fields["Prefix"], try !decoded(echo).utf8.elementsEqual(prefix.utf8) {
      throw bad
    }
    if flat && !prefixes.isEmpty { throw bad }
    if let echo = fields["Delimiter"], try decoded(echo) != (flat ? "" : "/") { throw bad }
    if let echo = fields["ContinuationToken"], !echo.utf8.elementsEqual(token.utf8) { throw bad }
    let count = contents.count + prefixes.count
    guard fields["StartAfter"]?.isEmpty != false, count <= (limit ?? 1000) else { throw bad }
    if exactObject {
      guard flat, token.isEmpty, limit == 1, count == 1, !prefix.hasSuffix("/"),
        let name = prefix.remoteName, validComponent(name)
      else { throw bad }
    }
    if let echo = fields["KeyCount"], Int(echo) != count { throw bad }
    if let echo = fields["MaxKeys"] {
      guard let maximum = Int(echo), maximum >= count else { throw bad }
    }
    entries.reserveCapacity(count)
    for n in contents + prefixes {
      let dir = n.localName == "CommonPrefixes"
      var nameField: String?
      var size: Int64?
      var date: String?
      var etag: String?
      for field in n.children ?? [] {
        switch field.localName {
        case "Key", "Prefix":
          guard nameField == nil, field.localName == (dir ? "Prefix" : "Key") else {
            throw Failure(L("Listagem incompleta ou ambígua."))
          }
          nameField = try decoded(field.stringValue ?? "")
        case "Size":
          guard size == nil, let length = Int64(field.stringValue ?? ""), length >= 0 else {
            throw Failure(L("Listagem incompleta ou ambígua."))
          }
          size = length
        case "LastModified":
          guard date == nil else { throw Failure(L("Listagem incompleta ou ambígua.")) }
          date = field.stringValue ?? ""
        case "ETag":
          guard etag == nil else { throw Failure(L("Listagem incompleta ou ambígua.")) }
          etag = field.stringValue ?? ""
        default: continue
        }
      }
      guard let key = nameField, key.utf8.starts(with: prefix.utf8) else {
        throw Failure(L("Prefixo inesperado."))
      }
      if exactObject {
        // A longer key can be the first result after a concurrent DELETE.
        // Never accept a sibling, child or a Unicode-equivalent spelling.
        guard key.utf8.elementsEqual(prefix.utf8), let name = key.remoteName,
          !dir, let size, let etag, let date
        else { throw bad }
        let entry = Entry(name: name, size: size, modified: timestamps.parse(date), etag: etag)
        guard entry.versioned, entry.modified != .distantPast else { throw bad }
        entries.append(entry)
        continue
      }
      if key == prefix {
        // Only an empty directory marker can be hidden. An object named
        // like a folder may contain real bytes that DELETE would discard.
        guard !rejectPrefixMarker, !prefix.isEmpty, !dir, size == 0 else {
          throw Failure(L("Listagem incompleta ou ambígua."))
        }
        continue
      }
      var name = String(decoding: key.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
      if dir {
        guard name.hasSuffix("/") else { throw Failure(L("Listagem incompleta.")) }
        name.removeLast()
      } else if size == nil {
        throw Failure(L("Listagem incompleta."))
      }
      entries.append(
        Entry(
          name: name, directory: dir, size: size ?? 0, modified: timestamps.parse(date),
          etag: etag ?? ""))
    }
    let next = fields["NextContinuationToken"] ?? ""
    let truncated = fields["IsTruncated"]
    guard (truncated == "true" && !next.isEmpty) || (truncated == "false" && next.isEmpty)
    else { throw Failure(L("Listagem incompleta.")) }
    if limit == 1 && count == 0 && !next.isEmpty { throw bad }
    if requirePrefix && count == 0 {
      guard next.isEmpty else { throw bad }
      throw Failure(L("Item não encontrado."), 404)
    }
    return (entries, next)
  }
  static func dav(_ data: Data, base: String, in folder: String = "", remaining: Int? = nil) throws
    -> [Entry]
  {
    guard let url = URL(string: base) else { throw Failure(L("Resposta WebDAV inválida.")) }
    return try DAVListing(base: url, folder: folder, remaining: remaining).parse(data)
  }
}
func httpDateFormatter() -> DateFormatter {
  let f = DateFormatter()
  f.locale = Locale(identifier: "en_US_POSIX")
  f.timeZone = TimeZone(secondsFromGMT: 0)
  f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
  return f
}
