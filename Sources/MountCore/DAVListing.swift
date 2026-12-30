import Foundation

/// Keep the successful properties of one response, never an XML object tree.
/// A failure anywhere discards the whole page, including already parsed rows.
final class DAVListing: NSObject, XMLParserDelegate {
  enum Query {
    case children
    case item(String)
    case collection
  }

  private struct Properties {
    var size: String?
    var modified: String?
    var etag: String?
    // A missing property and an explicitly empty resource type are
    // different. Never let two successful propstats override one another.
    var typeIsCollection: Bool?
    var collection: Bool { typeIsCollection == true }

    mutating func merge(_ other: Self) throws {
      if let size = other.size {
        guard self.size == nil else { throw DAVListing.invalid }
        self.size = size
      }
      if let modified = other.modified {
        guard self.modified == nil else { throw DAVListing.invalid }
        self.modified = modified
      }
      if let etag = other.etag {
        guard self.etag == nil else { throw DAVListing.invalid }
        self.etag = etag
      }
      if let type = other.typeIsCollection {
        guard typeIsCollection == nil else { throw DAVListing.invalid }
        typeIsCollection = type
      }
    }
  }

  private static var invalid: Failure { Failure(L("Listagem incompleta.")) }
  private let base: URL
  private let prefix: String
  private let folder: String
  private let remaining: Int?
  private let query: Query
  private let lock: DAVLockReader?
  private var sawParent = false
  private var names = [String]()
  private var entries = [Entry]()
  private var batches: (([Entry]) throws -> Void)?
  private var issue: Error?
  private var success = false, hasProperties = false, sawResponse = false
  private var status: String?, href: String?
  private var props = Properties(), current = Properties()
  private var unavailable: Properties?
  private var text: String?
  private let formatter = httpDateFormatter()
  private var times = [String: Date]()

  init(
    base: URL, folder: String, remaining: Int?, query: Query = .children, lock: DAVLockReader? = nil
  ) {
    self.lock = lock
    self.query = query
    self.base = base
    let path = base.path(percentEncoded: false)
    prefix = path.hasSuffix("/") ? path : path + "/"
    self.folder = folder
    self.remaining = remaining
  }

  func parse(_ data: Data) throws -> [Entry] {
    // DAV file paths are UTF-8. A multistatus never needs a document type.
    guard !data.contains(0), data.range(of: Data("<!DOCTYPE".utf8)) == nil else {
      throw Failure(L("XML inválido."))
    }
    try parse(XMLParser(data: data), batches: nil)
    return try Listing.checked(entries, in: folder)
  }

  func parse(_ parser: XMLParser, batches: (([Entry]) throws -> Void)?) throws {
    self.batches = batches
    defer { self.batches = nil }
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    parser.delegate = self
    let ok = parser.parse()
    if let issue { throw issue }
    guard ok, parser.parserError == nil, sawResponse, names.isEmpty else { throw Self.invalid }
    if case .collection = query, !sawParent { throw Self.invalid }
    if let batches, !entries.isEmpty { try batches(entries) }
  }

  private func stop(_ parser: XMLParser, _ error: Error) {
    guard issue == nil else { return }
    issue = error
    parser.abortParsing()
  }

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
    qualifiedName: String?, attributes: [String: String] = [:]
  ) {
    guard issue == nil else { return }
    let dav = namespaceURI == "DAV:" || (namespaceURI ?? "").isEmpty
    guard names.count < 64, text == nil else {
      stop(parser, Self.invalid)
      return
    }
    names.append(dav ? name : "")
    lock?.start(names, namespace: namespaceURI)
    guard dav else {
      if names.count == 1 || (names.count == 2 && name == "response") { stop(parser, Self.invalid) }
      return
    }
    switch names.count {
    case 1:
      if name != "multistatus" { stop(parser, Failure(L("Resposta WebDAV inválida."))) }
    case 2 where name == "response":
      sawResponse = true
      href = nil
      props = Properties()
      unavailable = nil
      success = false
    case 3 where names[1] == "response":
      if name == "href" || name == "status" {
        text = ""
      } else if name == "propstat" {
        current = Properties()
        status = nil
        hasProperties = false
      }
    case 4 where names[1] == "response" && names[2] == "propstat":
      if name == "status" { text = "" }
      if name == "prop" {
        if hasProperties { stop(parser, Self.invalid) }
        hasProperties = true
      }
    case 5 where names[1] == "response" && names[2] == "propstat" && names[3] == "prop":
      if name == "resourcetype" {
        guard current.typeIsCollection == nil else {
          stop(parser, Self.invalid)
          return
        }
        current.typeIsCollection = false
      } else if name == "getcontentlength" || name == "getetag" || name == "getlastmodified" {
        text = ""
      }
    case 6
    where name == "collection" && names[4] == "resourcetype"
      && names[1] == "response" && names[2] == "propstat" && names[3] == "prop":
      if current.collection { stop(parser, Self.invalid) }
      current.typeIsCollection = true
    default: break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    lock?.characters(string, in: names)
    guard text != nil, issue == nil else { return }
    text?.append(string)
    if (text?.utf8.count ?? 0) > 16384 { stop(parser, Self.invalid) }
  }
  func parser(_ parser: XMLParser, foundCDATA data: Data) {
    guard let string = String(data: data, encoding: .utf8) else {
      stop(parser, Self.invalid)
      return
    }
    self.parser(parser, foundCharacters: string)
  }

  func parser(
    _ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
    qualifiedName: String?
  ) {
    guard issue == nil, let field = names.popLast() else { return }
    lock?.end(field, in: names)
    do {
      if let value = text {
        text = nil
        switch field {
        case "href":
          guard href == nil, !value.isEmpty else { throw Self.invalid }
          href = value
        case "status":
          if names.count == 2 { throw Self.invalid }
          guard status == nil else { throw Self.invalid }
          status = value
        case "getcontentlength":
          guard current.size == nil else { throw Self.invalid }
          current.size = value
        case "getlastmodified":
          guard current.modified == nil else { throw Self.invalid }
          current.modified = value
        case "getetag":
          guard current.etag == nil else { throw Self.invalid }
          current.etag = value
        default: throw Self.invalid
        }
      } else if field == "propstat", names.count == 2, names[1] == "response" {
        guard let status else { throw Self.invalid }
        let code = try Self.statusCode(status)
        lock?.finishGroup(code)
        if code == 200 {
          guard hasProperties else { throw Self.invalid }
          try props.merge(current)
          success = true
        } else {
          // A denied resource type cannot be inferred from a file length.
          // Keep rejected fields separate, regardless of propstat order.
          guard current.typeIsCollection == nil else { throw Self.invalid }
          if unavailable == nil { unavailable = Properties() }
          try unavailable?.merge(current)
        }
      } else if field == "response", names.count == 1 {
        try appendResponse()
      }
    } catch { stop(parser, error) }
  }

  private static func statusCode(_ status: String) throws -> Int {
    if status == "HTTP/1.1 200 OK" { return 200 }
    let fields = status.split(separator: " ", maxSplits: 2)
    guard fields.count >= 2, !status.utf8.contains(where: { $0 < 32 || $0 == 127 }),
      ["HTTP/1.0", "HTTP/1.1", "HTTP/2", "HTTP/2.0", "HTTP/3", "HTTP/3.0"].contains(fields[0]),
      fields[1].utf8.count == 3, fields[1].utf8.allSatisfy({ (48...57).contains($0) }),
      let code = Int(fields[1]), (100...599).contains(code)
    else { throw Self.invalid }
    return code
  }

  /// A dot segment can only begin with "." or its percent escape. Keep
  /// Foundation's decoding for those cases without building a second path
  /// and an array of components for every ordinary file in a large folder.
  static func containsDotSegment(_ href: String, source: URL) -> Bool {
    var atStart = true
    for byte in href.utf8 {
      if atStart && (byte == UInt8(ascii: ".") || byte == UInt8(ascii: "%")) {
        return source.relativePath.split(separator: "/").contains { $0 == "." || $0 == ".." }
      }
      atStart = byte == UInt8(ascii: "/")
    }
    return false
  }

  private func appendResponse() throws {
    // Validate disjointness with the same duplicate checks as two 200
    // groups. Never copy a failed value into the accepted properties.
    if var unavailable { try unavailable.merge(props) }
    // Foundation resolves literal "." and ".." while constructing the
    // absolute URL. Check the source components before that can turn a
    // different href into a match for the requested collection or item.
    guard success, let href, let source = URL(string: href, relativeTo: base),
      !Self.containsDotSegment(href, source: source)
    else { throw Self.invalid }
    let url = source.absoluteURL
    guard url.host?.lowercased() == base.host?.lowercased(), url.scheme == base.scheme,
      url.port == base.port, url.user == nil, url.password == nil,
      url.query == nil, url.fragment == nil
    else { throw Self.invalid }
    let escaped = url.path(percentEncoded: true)
    guard !escaped.contains("%2F"), !escaped.contains("%2f"),
      var path = escaped.removingPercentEncoding
    else { throw Self.invalid }
    // A file, duplicate response or Unicode-equivalent but byte-distinct
    // path must not be mistaken for an empty directory.
    let selfPath =
      path.utf8.elementsEqual(prefix.utf8)
      || (prefix.utf8.count > 1 && path.utf8.elementsEqual(prefix.utf8.dropLast()))
    if selfPath {
      if case .item = query { throw CatalogItem.changed }
      guard !sawParent, props.collection else { throw Self.invalid }
      sawParent = true
      return
    }
    if case .collection = query { throw Self.invalid }
    if case .item(let requested) = query {
      guard entries.isEmpty, !props.collection, path.utf8.elementsEqual((prefix + requested).utf8)
      else {
        throw CatalogItem.changed
      }
    }
    if path.hasSuffix("/") {
      guard props.collection else { throw Self.invalid }
      path.removeLast()
    }
    guard path.utf8.starts(with: prefix.utf8) else {
      throw Failure(L("Listagem incompleta ou ambígua."))
    }
    try Listing.checkCapacity(entries.count, in: folder, remaining: remaining)
    let name = String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    let length = props.size.flatMap(Int64.init)
    guard props.collection || length != nil else { throw Self.invalid }
    let modified: Date
    if let stamp = props.modified {
      if let cached = times[stamp] {
        modified = cached
      } else {
        modified = formatter.date(from: stamp) ?? .distantPast
        if times.count < 4096 { times[stamp] = modified }
      }
    } else {
      modified = .distantPast
    }
    entries.append(
      Entry(
        name: name, directory: props.collection, size: length ?? 0,
        modified: modified, etag: props.etag ?? ""))
    if let batches, entries.count == CatalogCodec.pageSize {
      try batches(entries)
      entries.removeAll(keepingCapacity: true)
    }
  }
}
