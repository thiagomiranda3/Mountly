import Foundation
import Network
import Synchronization

package struct UploadEvent: Sendable {
  package enum Stage: Sendable {
    case receiving
    case progress(UploadSample)
    case confirmed
    case refused(String)
    case failed(String)
    case moving
    case moved
    case moveFailed(String)
    case s3DeletionFailed(String)
    case retaining
    case retained(String)
    case retentionFailed(String)
  }
  package let id: UUID
  package let path: String
  package let stage: Stage

  package init(id: UUID, path: String, stage: Stage) {
    self.id = id
    self.path = path
    self.stage = stage
  }
}

/// User-session compatibility transport for the native macOS WebDAV client.
package final class Bridge: @unchecked Sendable {
  // A synchronous read of a mounted volume can occupy a worker from
  // Swift's cooperative pool while the kernel waits for this very process.
  // Service the volume independently, without a resident thread per disk.
  static let requests = DispatchQueue(
    label: "Mountly.filesystem", qos: .userInitiated, attributes: .concurrent,
    autoreleaseFrequency: .workItem)
  package let storage: Storage
  let attachment = Mutex<Mount.Attachment?>(nil)
  let pages = FolderPages()
  let image: LocalImage?
  let imageConnections: ImageConnections?
  package let edits: EditSession?
  package let openedAt = Date()
  package var isLocal: Bool { image != nil }
  package static func local(
    _ storage: Storage, session: UInt64? = nil, progress: (@Sendable (Int) async -> Void)? = nil
  )
    async throws -> Bridge
  {
    if storage.profile.writableDisk { return try await editing(storage, session: session) }
    return try await Bridge(
      storage, image: LocalImage.build(storage, session: session, progress: progress))
  }
  private let listener: NWListener
  private let startup = ListenerStartup()
  private let password = UUID().uuidString + UUID().uuidString
  func credentialFile() throws -> FileHandle {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    let fd = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { throw Failure(L("Falha ao preparar a sessão local.")) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard unlink(path) == 0 else { throw Failure(L("Falha ao proteger a sessão local.")) }
    for value in ["mountly", password, "", "", ""] {
      try file.write(
        contentsOf: withUnsafeBytes(of: UInt32(value.utf8.count).bigEndian) { Data($0) })
      try file.write(contentsOf: Data(value.utf8))
    }
    try file.seek(toOffset: 0)
    return file
  }
  private let route = "/" + UUID().uuidString.lowercased()
  private let events: @Sendable (UploadEvent) -> Void
  private let locks = Locks()
  private let versions: FinderVersions?
  private let nativeReads = NativeReadDelivery()
  private let journalRoot: URL
  package init(
    _ storage: Storage, image: LocalImage? = nil, edits: EditSession? = nil,
    journalRoot: URL = Journal.root,
    events: @escaping @Sendable (UploadEvent) -> Void = { _ in }
  ) throws {
    if storage.profile.kind == .crypt && (image == nil || edits != nil) {
      throw Failure(L("Protocolo incompatível."))
    }
    self.storage = storage
    versions =
      storage.profile.protectFinderDeletes == true && storage.profile.kind.web
        && storage.profile.canWrite && image == nil
      ? FinderVersions() : nil
    self.image = image
    imageConnections = image == nil ? nil : ImageConnections()
    self.edits = edits
    self.events = events
    self.journalRoot = journalRoot
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let params = NWParameters(tls: nil, tcp: tcp)
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: params)
  }
  package func start() async throws -> URL {
    let port = try await startup.port(
      start: { signal in
        listener.newConnectionHandler = { [weak self] conn in
          guard let self else {
            conn.cancel()
            return
          }
          let arrival = image == nil ? nativeReads.arriving() : nil
          conn.start(queue: .global(qos: .userInitiated))
          Task(executorPreference: Self.requests) { await self.serve(conn, arrival: arrival) }
        }
        listener.stateUpdateHandler = { [weak listener] state in
          switch state {
          case .ready:
            signal.yield(listener?.port?.rawValue ?? 0)
            signal.finish()
          case .failed(let error):
            signal.finish(throwing: error)
          case .cancelled:
            signal.finish(throwing: CancellationError())
          default: return
          }
          listener?.stateUpdateHandler = nil
        }
        listener.start(queue: DispatchQueue(label: "Mountly.local"))
      }, cancel: { listener.cancel() })
    return URL(string: "http://127.0.0.1:\(port)\(route)/")!
  }
  deinit { stop() }
  package func stop() {
    startup.stop()
    listener.cancel()
    imageConnections?.stop()
    nativeReads.stop()
    storage.stopReading()
  }
  private func parse(_ target: String) throws -> String {
    guard let components = URLComponents(string: target), components.query == nil else {
      throw Failure(L("URL inválida."), 400)
    }
    let raw = components.percentEncodedPath
    guard raw == route || raw.hasPrefix(route + "/") else {
      throw Failure(L("Destino inválido."), 404)
    }
    return try raw.dropFirst(route.count).split(separator: "/").map {
      guard let name = String($0).removingPercentEncoding, validComponent(name) else {
        throw Failure(L("Nome inválido."), 400)
      }
      return name
    }.joined(separator: "/")
  }
  private func serveImage(_ io: HTTP, image: LocalImage, clients: ImageConnections) async throws {
    guard clients.accept(io.conn) else { return }
    defer { clients.remove(io.conn) }
    for index in 0..<ImageConnections.limit {
      let request = try await io.headers()
      io.sent = false
      let fields = request.fields
      guard let port = listener.port, fields["host"] == "127.0.0.1:\(port.rawValue)",
        fields["origin"] == nil, fields["sec-fetch-site"] == nil,
        request.target == route + "/Mountly.dmg"
      else {
        throw Failure(L("Acesso recusado."), 403)
      }
      io.reusable = index + 1 < ImageConnections.limit && io.canReuse(fields)
      guard clients.received(io.conn, reusable: io.reusable) else { return }
      do { try await image.serve(io, headers: fields, storage: storage) } catch {
        clients.failed(error)
        throw error
      }
      guard io.reusable else { return }
      clients.next(io.conn)
    }
  }

  private func serve(_ conn: NWConnection, arrival: NativeReadFlights.Ticket?) async {
    // Authentication, HTTP preconditions, exact spelling, version and
    // session validation still precede any access to the shared bytes.
    defer { if let arrival { nativeReads.abandon(arrival) } }
    let io = HTTP(conn)
    let requestID = UUID()
    var uploadPath = ""
    var pendingCreated = false
    var activeRead: (path: String, session: UInt64)?
    var nativeGET = false
    defer { conn.cancel() }
    do {
      if let image, let imageConnections {
        try await serveImage(io, image: image, clients: imageConnections)
        return
      }
      let request = try await io.headers()
      let h = request.fields
      guard let port = listener.port, h["host"] == "127.0.0.1:\(port.rawValue)", h["origin"] == nil,
        h["sec-fetch-site"] == nil
      else { throw Failure(L("Acesso recusado."), 403) }
      guard
        h["authorization"] == "Basic " + Data(("mountly:" + password).utf8).base64EncodedString()
      else {
        try await io.respond(401, ["WWW-Authenticate": "Basic realm=\"Mountly\""])
        return
      }
      let write = storage.profile.canWrite
      let dav = [
        "DAV": write ? "1, 2" : "1",
        "Allow": "OPTIONS, GET, HEAD, PROPFIND"
          + (write ? ", LOCK, UNLOCK, PUT, MKCOL, DELETE, MOVE" : ""),
      ]
      if request.method == "OPTIONS" {
        try await io.respond(200, dav)
        return
      }
      nativeGET =
        request.method == "GET"
        && (h["user-agent"]?.hasPrefix("WebDAVFS/") == true || attachment.withLock { $0 != nil })
      let visible = try parse(request.target)
      let browsing = ["PROPFIND", "GET", "HEAD"].contains(request.method)
      if !browsing, pages.contains(visible) {
        throw Failure(L("Somente leitura."), 403)
      }
      if request.method == "PUT" { uploadPath = visible }
      let conditions = try HTTPConditions(h)
      let body = try HTTP.Body(h, upload: request.method == "PUT")
      let readSession = storage.sessionGeneration
      let result = try await resolve(visible, browsing: browsing)
      let path = result.path
      let tracked = nativeGET && storage.profile.kind != .demo
      let full = tracked && h["range"] == nil
      let ticket = tracked ? nativeReads.ticket(path, full: full, arrival: arrival) : nil
      if !tracked && (request.method != "GET" || h["range"] == nil) {
        nativeReads.invalidate(browsing ? path : nil)
      }
      var complete = false
      defer {
        if full, let ticket { nativeReads.finish(ticket, success: complete) }
      }
      let expectsContinue = h["expect"]?.lowercased() == "100-continue"
      if request.method != "PUT" {
        if expectsContinue { try await io.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
        try await io.consume(body, to: nil)
      }
      func requestedEntry() async throws -> Entry {
        if let page = result.page { return page }
        if conditions.needsCurrentEntry {
          return try await storage.conditionalEntry(path, session: readSession)
        }
        return try await storage.stat(path, browsing: true, session: readSession)
      }
      switch request.method {
      case "PROPFIND":
        // Only the native, unconditional, depth-zero root metadata probe
        // can use this hint. A real entry, listing, content request, write
        // or conditional lookup must follow the usual resolution path.
        if visible == "._.", h["depth"] == "0", h["user-agent"]?.hasPrefix("WebDAVFS/") == true,
          h["if"] == nil, !conditions.needsCurrentEntry, storage.nativeRootSidecarAbsent
        {
          try storage.checkReadSession(readSession)
          try await io.respond(404, ["Cache-Control": "no-store"])
          return
        }
        let generation = readSession
        let e = try await requestedEntry()
        try conditions.require(e)
        let formatter = httpDateFormatter()
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
        xml += properties(visible, e, formatter)
        versions?.observe(path, e, session: generation)
        var children = [Entry]()
        if e.directory && h["depth"] != "0" {
          if let slice = result.items {
            children = Array(slice)
          } else {
            children = pages.entries(try await storage.finderList(path))
          }
        }
        try storage.checkReadSession(generation)
        let stream = children.count > 512
        if stream { try await io.startListing() }
        for child in children {
          versions?.observe(path.appendingRemote(child.name), child, session: generation)
          xml += properties(visible.appendingRemote(child.name), child, formatter)
          if stream && xml.utf8.count >= 65536 {
            try storage.checkReadSession(generation)
            try await io.chunk(xml)
            xml.removeAll(keepingCapacity: true)
          }
        }
        try storage.checkReadSession(generation)
        xml += "</D:multistatus>"
        if stream {
          try await io.chunk(xml)
          try await io.chunk("")
        } else {
          try await io.respond(
            207, ["Content-Type": "application/xml; charset=utf-8"], Data(xml.utf8))
        }
      case "GET", "HEAD":
        let token = readSession
        let e = try await requestedEntry()
        try storage.checkReadSession(token)
        var fields = [
          "Accept-Ranges": "bytes", "Content-Type": "application/octet-stream",
          "Last-Modified": httpDateFormatter().string(from: e.modified),
        ]
        if !e.etag.isEmpty { fields["ETag"] = e.etag }
        if e.directory && request.method == "GET" { throw Failure(L("Pasta."), 405) }
        if try conditions.notModified(e) {
          try await io.respond(304, fields)
          return
        }
        let sentRange = request.method == "GET" ? h["range"] : nil
        let nativeRange = sentRange != nil && nativeGET
        let requested: String?
        if let raw = sentRange, raw.prefix(6).lowercased() == "bytes=", conditions.permitsRange(e) {
          requested = raw.hasPrefix("bytes=") ? raw : "bytes=" + raw.dropFirst(6)
        } else {
          // A full 200 in place of a native range would start at the wrong byte.
          if nativeRange {
            try await io.respond(412)
            return
          }
          requested = nil
        }
        let range: Range<Int64>
        do {
          range = try Self.range(requested, size: e.size, exact: nativeRange)
        } catch let failure as Failure where failure.status == 416 {
          // WebDAVFS may issue a fixed-width read while its full GET is
          // still downloading. A short 206 can appear as a zero-padded
          // read. Reject the range so the client uses its full download.
          try await io.respond(
            416, ["Content-Range": "bytes */\(e.size)", "Cache-Control": "no-store"])
          return
        }
        versions?.observe(path, e, session: token)
        if requested != nil {
          fields["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound-1)/\(e.size)"
        }
        let status = requested == nil ? 200 : 206
        // Only a protected, writable WebDAV network volume needs a
        // receipt. Hash on the request task, never under the shared lock.
        var receipt =
          request.method == "GET" && storage.profile.kind == .dav
          ? versions?.beginRead(path, e, range: range, session: token) : nil
        defer {
          if let receipt { versions?.endRead(receipt, success: complete) }
        }
        if request.method == "GET" && !range.isEmpty {
          activeRead = (path, token)
          // Demo's virtual 100 GiB of zeros have no upstream dependency.
          if tracked {
            try await nativeReads.send(
              io, storage: storage, path: path, entry: e, range: range,
              session: token, status: status, fields: fields, ticket: ticket, receipt: &receipt)
            complete = true
            return
          }
          // Other HTTP clients can validate a streaming response against
          // Content-Length. Keep their low-latency first read.
          var start = range.lowerBound
          if e.versioned && range.count >= 2 << 20 && start == 0 {
            let initial = try await storage.networkRead(
              path, entry: e, at: 0, count: 64 << 10, session: token)
            try storage.checkReadSession(token)
            try await io.respond(status, fields, length: range.count)
            try await io.send(initial)
            receipt?.received(initial)
            storage.readActivity.received(path, at: start, count: initial.count)
            start = Int64(initial.count)
          }
          var delivered = start
          try await storage.consume(
            path, entry: e, range: start..<range.upperBound, browsing: true, session: token
          )
          { data in
            try storage.checkReadSession(token)
            let probe = !io.sent && start == 0 && range.count >= 2 << 20 && !e.versioned
            if !io.sent { try await io.respond(status, fields, length: range.count) }
            try await io.send(data)
            receipt?.received(data)
            storage.readActivity.received(path, at: delivered, count: data.count)
            delivered += Int64(data.count)
            // A speculative reader may abandon the full GET after a seek.
            if probe { try await Task.sleep(for: .milliseconds(20)) }
          }
        } else {
          try await io.respond(status, fields, length: range.count)
        }
        complete = true
      default:
        guard write, !path.isEmpty else { throw Failure(L("Somente leitura."), 403) }
        if path.remoteParts.contains(where: {
          [".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd"].contains($0)
        }) {
          throw Failure(L("Metadado reservado."), 403)
        }
        if storage.profile.protectFinderDeletes == true, S3Trash.original(path) != nil,
          ["PUT", "MOVE", "MKCOL"].contains(request.method)
        {
          throw Storage.deleteBlocked
        }
        if conditions.needsCurrentEntry, request.method == "LOCK" || request.method == "UNLOCK" {
          let (_, entry) = try await storage.resolvedItem(path, fresh: true, session: readSession)
          try conditions.require(entry)
        }
        switch request.method {
        case "LOCK":
          let token = try await locks.acquire(path, h["if"])
          let body =
            "<D:prop xmlns:D=\"DAV:\"><D:lockdiscovery><D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope><D:depth>0</D:depth><D:timeout>Second-600</D:timeout><D:locktoken><D:href>\(token)</D:href></D:locktoken></D:activelock></D:lockdiscovery></D:prop>"
          try await io.respond(
            200, ["Lock-Token": "<\(token)>", "Content-Type": "application/xml"], Data(body.utf8))
        case "UNLOCK":
          try await locks.release(path, h["lock-token"])
          try await io.respond(204)
        case "PUT":
          uploadPath = path
          let token = storage.sessionGeneration
          try await locks.check(path, h["if"])
          let (path, prior) = try await storage.resolvedItem(
            path, fresh: conditions.needsCurrentEntry, session: token)
          try conditions.require(prior)
          let baseline: Data?
          // Freeze the DAV precondition before consuming the Mac's PUT.
          // Some servers reuse the ETag after an in-place replacement.
          if let prior, !prior.versioned || storage.profile.kind == .dav {
            baseline = try await Data(storage.verifyUpload(path, entry: prior))
          } else {
            baseline = nil
          }
          let journal = try Journal(
            profile: storage.profile, path: path, size: body.size,
            version: prior?.etag ?? "", base: journalRoot)
          pendingCreated = true
          events(UploadEvent(id: requestID, path: path, stage: .receiving))
          let report = UploadReporter { [events] value in
            events(UploadEvent(id: requestID, path: path, stage: .progress(value)))
          }
          let file = try JournalWriter(journal, progress: report.step(.receiving))
          if expectsContinue { try await io.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
          let expected = try await io.consume(body, to: file)
          try file.finish()
          try journal.beginUpload(expected)
          do {
            try await storage.apply(
              .put(journal.file, prior), to: path, expected: expected, baseline: baseline,
              conditions: conditions, session: token, journal: journal,
              progress: report)
          } catch {
            try? journal.recordFailure(error)
            throw error
          }
          try journal.confirmed()
          events(UploadEvent(id: requestID, path: path, stage: .confirmed))
          try await io.respond(prior == nil ? 201 : 204)
        case "MKCOL":
          try await storage.apply(.mkdir, to: path, conditions: conditions, session: readSession)
          try await io.respond(201)
        case "DELETE":
          try await locks.check(path, h["if"])
          let protect = storage.profile.protectFinderDeletes == true
          if protect { events(UploadEvent(id: requestID, path: path, stage: .retaining)) }
          do {
            if let saved = try await storage.deleteFromFinder(
              path, ifMatch: conditions.singleStrongMatch, versions: versions,
              conditions: conditions)
            {
              events(UploadEvent(id: requestID, path: path, stage: .retained(saved)))
            }
          } catch {
            if protect {
              events(
                UploadEvent(
                  id: requestID, path: path, stage: .retentionFailed(error.localizedDescription)))
            } else if storage.profile.kind == .s3 {
              events(UploadEvent(
                id: requestID, path: path, stage: .s3DeletionFailed(error.localizedDescription)))
            }
            throw error
          }
          try await io.respond(204)
        case "MOVE":
          try await locks.check(path, h["if"])
          let dest = try parse(h["destination"] ?? "")
          if storage.profile.protectFinderDeletes == true,
            S3Trash.original(dest) != nil
              || dest.remoteParts.contains(where: {
                [".trashes", ".trash"].contains($0.lowercased())
                  || $0.lowercased().hasPrefix(".trash-")
              })
          {
            throw Storage.deleteBlocked
          }
          guard !pages.contains(dest) else { throw Failure(L("Somente leitura."), 403) }
          try await locks.check(dest, h["if"])
          let protect = storage.profile.kind == .s3
          if protect { events(UploadEvent(id: requestID, path: path, stage: .moving)) }
          do {
            try await storage.apply(
              .move(dest), to: path, conditions: conditions, session: readSession,
              moveRoot: journalRoot)
            if protect { events(UploadEvent(id: requestID, path: path, stage: .moved)) }
          } catch {
            if protect {
              events(UploadEvent(id: requestID, path: path, stage: .moveFailed(error.localizedDescription)))
            }
            throw error
          }
          try await io.respond(201)
        default: throw Failure(L("Operação indisponível."), 405)
        }
      }
    } catch {
      let status = (error as? Failure)?.status ?? 500
      if let activeRead, activeRead.session == storage.sessionGeneration {
        storage.readActivity.failed(activeRead.path, error: error)
      }
      if io.method == "PUT" {
        let stage: UploadEvent.Stage =
          pendingCreated
          ? .failed(error.localizedDescription) : .refused(error.localizedDescription)
        events(UploadEvent(id: requestID, path: uploadPath, stage: stage))
      }
      if !io.sent {
        // WebDAVFS retries 503 on open in a tight loop. Return one failed
        // dependency to the caller and preserve the original cause above.
        let dependency = nativeGET && (500...599).contains(status) && status != 507
        try? await io.respond(dependency ? 424 : status)
      }
    }
  }
  static func range(_ header: String?, size: Int64, exact: Bool = false) throws -> Range<Int64> {
    guard let header else { return 0..<size }
    let bad = Failure(L("Intervalo inválido."), 416)
    guard let m = header.wholeMatch(of: /bytes=(\d*)-(\d*)/), size > 0 else { throw bad }
    if m.1.isEmpty {
      guard let n = Int64(m.2), n > 0, !exact || n <= size else { throw bad }
      return max(0, size - n)..<size
    }
    guard let a = Int64(m.1), a < size else { throw bad }
    if m.2.isEmpty { return a..<size }
    guard let b = Int64(m.2), b >= a, !exact || b < size else { throw bad }
    return a..<(min(b, size - 1) + 1)
  }
  private func properties(_ path: String, _ e: Entry, _ date: DateFormatter) -> String {
    let href =
      route + "/" + path.remoteParts.map(escape).joined(separator: "/")
      + (e.directory && !path.isEmpty ? "/" : "")
    let type = e.directory ? "<D:collection/>" : ""
    let size = e.directory ? "" : "<D:getcontentlength>\(e.size)</D:getcontentlength>"
    let tag = e.etag.isEmpty ? "" : "<D:getetag>\(e.etag.xml)</D:getetag>"
    return
      "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype>\(type)</D:resourcetype>\(size)\(tag)<D:getlastmodified>\(date.string(from:e.modified))</D:getlastmodified><D:displayname>\(e.name.xml)</D:displayname></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
  }
}
extension String {
  fileprivate var xml: String {
    replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }
}
private actor Locks {
  var items = [String: (String, Date)]()
  func check(_ path: String, _ header: String?) throws {
    if let (token, date) = items[path], date > Date(), header?.contains(token) != true {
      throw Failure(L("Bloqueado."), 423)
    }
  }
  func acquire(_ path: String, _ header: String?) throws -> String {
    try check(path, header)
    let token = items[path]?.0 ?? "opaquelocktoken:" + UUID().uuidString
    items[path] = (token, Date().addingTimeInterval(600))
    return token
  }
  func release(_ path: String, _ header: String?) throws {
    try check(path, header)
    items[path] = nil
  }
}
