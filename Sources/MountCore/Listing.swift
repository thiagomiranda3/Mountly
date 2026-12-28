import Foundation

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
  static func unix(_ data: Data, in folder: String = "") throws -> [Entry] {
    guard let text = String(data: data, encoding: .utf8) else {
      throw Failure("Listagem sem UTF-8.")
    }
    var entries = [Entry]()
    func dateParser(_ format: String) -> DateFormatter {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.dateFormat = format
      f.defaultDate = Calendar.current.startOfDay(for: Date())
      return f
    }
    let recent = dateParser("MMM d HH:mm")
    let older = dateParser("MMM d yyyy")
    var times = [Substring: Date]()
    for line in text.split(whereSeparator: \.isNewline) {
      if line.hasPrefix("total ") || line.first == "l" { continue }
      let bad = Failure(L("Formato de listagem incompatível."))
      guard line.first == "d" || line.first == "-" else { throw bad }
      // Some SFTP v3 servers omit the hard-link count. Consume one delimiter
      // after the time and preserve all whitespace belonging to the filename.
      var fields = line.split(maxSplits: 8, whereSeparator: { $0 == " " || $0 == "\t" })
      if fields.count >= 7 && Int64(fields[4]) == nil {
        fields = line.split(maxSplits: 7, whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count == 8 else { throw bad }
      } else {
        guard fields.count == 9, Int(fields[1]) != nil else { throw bad }
      }
      let i = fields.count - 5
      guard let size = Int64(fields[i]), Int(fields[i + 2]) != nil else { throw bad }
      let stamp = line[fields[i + 1].startIndex..<fields[i + 3].endIndex]
      let start = line.index(after: fields[i + 3].endIndex)
      let name = String(line[start...])
      if name == "." || name == ".." { continue }
      let modified: Date
      if let cached = times[stamp] {
        modified = cached
      } else {
        modified = (stamp.contains(":") ? recent : older).date(from: String(stamp)) ?? .distantPast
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
  static func s3(_ data: Data, prefix: String) throws -> ([Entry], String) {
    let xml = try document(data)
    guard let top = xml.rootElement(), top.localName == "ListBucketResult" else {
      throw Failure(L("Resposta S3 inválida."))
    }
    var entries = [Entry]()
    let basic = ISO8601DateFormatter()
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for n in children(top, "Contents") + children(top, "CommonPrefixes") {
      let dir = n.localName == "CommonPrefixes"
      let key = value(n, dir ? "Prefix" : "Key")
      guard key.utf8.starts(with: prefix.utf8) else { throw Failure(L("Prefixo inesperado.")) }
      if key == prefix {
        // Only an empty directory marker can be hidden. An object named
        // like a folder may contain real bytes that DELETE would discard.
        guard !prefix.isEmpty, !dir, value(n, "Size") == "0" else {
          throw Failure(L("Listagem incompleta ou ambígua."))
        }
        continue
      }
      var name = String(decoding: key.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
      if dir && name.hasSuffix("/") { name.removeLast() }
      guard dir || Int64(value(n, "Size")) != nil else { throw Failure(L("Listagem incompleta.")) }
      let date = value(n, "LastModified")
      entries.append(
        Entry(
          name: name, directory: dir, size: Int64(value(n, "Size")) ?? 0,
          modified: iso.date(from: date) ?? basic.date(from: date) ?? .distantPast,
          etag: value(n, "ETag")))
    }
    let next = value(top, "NextContinuationToken")
    let truncated = value(top, "IsTruncated")
    guard children(top, "IsTruncated").count == 1,
      children(top, "NextContinuationToken").count <= 1,
      (truncated == "true" && !next.isEmpty) || (truncated == "false" && next.isEmpty)
    else {
      throw Failure(L("Listagem incompleta."))
    }
    return (entries, next)
  }
  static func dav(_ data: Data, base: String, in folder: String = "") throws -> [Entry] {
    let xml = try document(data)
    guard let top = xml.rootElement(), top.localName == "multistatus" else {
      throw Failure(L("Resposta WebDAV inválida."))
    }
    let formatter = httpDateFormatter()
    let url = URL(string: base)!
    var entries = [Entry]()
    let responses = children(top, "response")
    guard !responses.isEmpty else { throw Failure(L("Listagem incompleta.")) }
    for n in responses {
      let href = value(n, "href")
      guard !href.isEmpty, let item = URL(string: href, relativeTo: url)?.absoluteURL,
        let stat = children(n, "propstat").first(where: {
          value($0, "status").split(separator: " ").dropFirst().first == "200"
        }),
        let prop = children(stat, "prop").first
      else { throw Failure(L("Listagem incompleta.")) }
      if item.pathComponents == url.pathComponents { continue }
      guard item.pathComponents.dropLast().elementsEqual(url.pathComponents)
      else { throw Failure(L("Listagem incompleta ou ambígua.")) }
      let dir = children(prop, "resourcetype").contains { !children($0, "collection").isEmpty }
      guard dir || Int64(value(prop, "getcontentlength")) != nil else {
        throw Failure(L("Listagem incompleta."))
      }
      entries.append(
        Entry(
          name: item.lastPathComponent, directory: dir,
          size: Int64(value(prop, "getcontentlength")) ?? 0,
          modified: formatter.date(from: value(prop, "getlastmodified")) ?? .distantPast,
          etag: value(prop, "getetag")))
    }
    return try checked(entries, in: folder)
  }
}
func httpDateFormatter() -> DateFormatter {
  let f = DateFormatter()
  f.locale = Locale(identifier: "en_US_POSIX")
  f.timeZone = TimeZone(secondsFromGMT: 0)
  f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
  return f
}
