import Foundation

/// Keep the successful properties of one response, never an XML object tree.
/// A failure anywhere discards the whole page, including already parsed rows.
final class DAVListing: NSObject, XMLParserDelegate {
  private struct Properties {
    var size: String?
    var modified: String?
    var etag: String?
    var collection = false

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
      collection = collection || other.collection
    }
  }

  private static var invalid: Failure { Failure(L("Listagem incompleta.")) }
  private let base: URL
  private let prefix: String
  private let folder: String
  private let remaining: Int?
  private let requested: String?
  private var names = [String]()
  private var entries = [Entry]()
  private var batches: (([Entry]) throws -> Void)?
  private var issue: Error?
  private var success = false, hasProperties = false, sawResponse = false
  private var status: String?, href: String?
  private var props = Properties(), current = Properties()
  private var text: String?
  private let formatter = httpDateFormatter()
  private var times = [String: Date]()

  init(base: URL, folder: String, remaining: Int?, requested: String? = nil) {
    self.requested = requested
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
      if name == "getcontentlength" || name == "getetag" || name == "getlastmodified" {
        text = ""
      }
    case 6
    where name == "collection" && names[4] == "resourcetype"
      && names[1] == "response" && names[2] == "propstat" && names[3] == "prop":
      current.collection = true
    default: break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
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
        guard let status, let code = status.split(separator: " ").dropFirst().first,
          code.count == 3, let statusCode = Int(code)
        else { throw Self.invalid }
        if statusCode == 200 {
          guard hasProperties else { throw Self.invalid }
          try props.merge(current)
          success = true
        }
      } else if field == "response", names.count == 1 {
        try appendResponse()
      }
    } catch { stop(parser, error) }
  }

  private func appendResponse() throws {
    guard success, let href, let url = URL(string: href, relativeTo: base)?.absoluteURL,
      url.host?.lowercased() == base.host?.lowercased(), url.scheme == base.scheme,
      url.port == base.port, url.user == nil, url.password == nil,
      url.query == nil, url.fragment == nil
    else { throw Self.invalid }
    let escaped = url.path(percentEncoded: true)
    guard !escaped.contains("%2F"), !escaped.contains("%2f"),
      var path = escaped.removingPercentEncoding
    else { throw Self.invalid }
    if path == prefix || (prefix.count > 1 && path == prefix.dropLast()) {
      guard requested == nil else { throw CatalogItem.changed }
      return
    }
    if let requested {
      guard entries.isEmpty, !props.collection, path.utf8.elementsEqual((prefix + requested).utf8) else {
        throw CatalogItem.changed
      }
    }
    if path.hasSuffix("/") { path.removeLast() }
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
