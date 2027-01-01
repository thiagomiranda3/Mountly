import Foundation
import Network
import Synchronization

package struct UploadEvent: Sendable {
  package enum Stage: Sendable {
    case receiving
    case progress(UploadSample)
    case confirmed
    case openingBlocked
    case refused(String)
    case failed(String)
    case moving
    case moved
    case moveFailed(String)
    case s3DeletionFailed(String)
    case retaining
    case retained(String)
    case retentionReview(String)
    case retentionFailed(String)
    case saveFolderFailed(String)
    case saveAttributesFailed(String)
    case deletionBlocked
    case archiveMetadataKept
  }
  package let id: UUID
  package let path: String
  package let stage: Stage
  /// A native create or Finder progress record is not a receipt for
  /// the user's document. Never clear a save warning on its behalf.
  package let provisional: Bool

  // The mounted filesystem can flush less than the user selected.
  // This confirms only the bytes in the completed request.
  package let confirmedBytes: Int64?

  /// The server confirmed this upload but WebDAVFS may still report the
  /// size of the initial reservation. Do not retry the write on this basis.
  package let needsFinderRefresh: Bool

  /// A complete, sealed journal matched the received bytes and the
  /// file was unchanged at the time of the failure. Never infer this
  /// from a path or from the existence of a receiving journal alone.
  package let localCopyVerified: Bool
  package let recovery: FinderRecovery?

  package init(
    id: UUID, path: String, stage: Stage, provisional: Bool = false,
    localCopyVerified: Bool = false, confirmedBytes: Int64? = nil, recovery: FinderRecovery? = nil,
    needsFinderRefresh: Bool = false
  ) {
    self.id = id
    self.path = path
    self.stage = stage
    self.provisional = provisional
    self.localCopyVerified = localCopyVerified
    if case .failed = stage, localCopyVerified, !provisional {
      self.recovery = recovery
    } else {
      self.recovery = nil
    }
    self.confirmedBytes = confirmedBytes
    if case .confirmed = stage, !provisional {
      self.needsFinderRefresh = needsFinderRefresh
    } else {
      self.needsFinderRefresh = false
    }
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
  let pages: FolderPages
  let image: LocalImage?
  let connections = LoopbackConnections()
  var imageConnections: LoopbackConnections? { image == nil ? nil : connections }
  package let edits: EditSession?
  package let openedAt = Date()
  package var isLocal: Bool { image != nil }
  package var legacyEditingDisk: Bool { edits != nil && image?.isHFS == false }
  package static func local(
    _ storage: Storage, session: UInt64? = nil, journalRoot: URL = Journal.root,
    progress: (@Sendable (Int) async -> Void)? = nil
  )
    async throws -> Bridge
  {
    if storage.profile.writableDisk { return try await editing(storage, session: session) }
    return try await Bridge(
      storage,
      image: LocalImage.build(
        storage, session: session, journalRoot: journalRoot, progress: progress),
      journalRoot: journalRoot)
  }
  private let listener: NWListener
  private let startup = ListenerStartup()
  private let password: String
  private let authorization: String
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
  private let writes: FinderWrites
  private let versions: FinderVersions?
  private let nativeReads = NativeReadDelivery()
  #if DEBUG
    // Snapshot an immutable object, never an inout optional function.
    // Repeated reads of the latter can accumulate reabstraction thunks
    // and overflow the test thread stack when the callback is cleared.
    final class TestObserver: Sendable {
      typealias Read = @Sendable (Int64, Range<Int64>, Bool) -> Void
      typealias Response = @Sendable (String, String, Int, String, Int) -> Void
      typealias Upload = @Sendable (String, Int64?) -> Void
      let read: Read?
      let response: Response?
      let upload: Upload?
      init(read: Read? = nil, response: Response? = nil, upload: Upload? = nil) {
        self.read = read
        self.response = response
        self.upload = upload
      }
    }
    let testObserver = Mutex<TestObserver?>(nil)

    static func carriesFileDate(_ names: Dictionary<String, String>.Keys) -> Bool {
      names.contains { field in
        if ["date", "timeout", "if-modified-since", "if-unmodified-since"].contains(field) {
          return false
        }
        return ["modified", "time", "date", "creation", "created"].contains {
          field.contains($0)
        }
      }
    }
  #endif
  package init(
    _ storage: Storage, image: LocalImage? = nil, edits: EditSession? = nil,
    journalRoot: URL = Journal.root,
    events: @escaping @Sendable (UploadEvent) -> Void = { _ in }
  ) throws {
    if storage.profile.kind == .crypt && (image == nil || edits != nil) {
      throw Failure(L("Protocolo incompatível."))
    }
    self.storage = storage
    let kind = storage.profile.kind
    self.pages = storage.finderPages(
      reservations: image == nil && (kind.usesRename || kind == .dav)
        ? FinderReservations(profile: storage.profile, root: journalRoot) : nil)
    let password = UUID().uuidString + UUID().uuidString
    self.password = password
    authorization = "Basic " + Data(("mountly:" + password).utf8).base64EncodedString()
    let protect = storage.profile.protectFinderDeletes == true && kind.web
    let reads =
      storage.profile.canWrite && image == nil && (kind.web || kind.usesRename)
      ? FinderVersions(webDAV: kind == .dav, editing: true, protectsDeletes: protect) : nil
    // Only protected web services use directory witnesses for trash.
    // Other writable services track actual GETs, never entire listings.
    self.versions = protect ? reads : nil
    self.image = image
    self.edits = edits
    self.writes = FinderWrites(
      storage: storage, journalRoot: journalRoot, versions: reads, events: events)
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
    connections.stop(finishingActive: image == nil)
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
  private func serve(_ conn: NWConnection, arrival first: NativeReadFlights.Ticket?) async {
    // An arrival hint belongs to exactly one request, never to an idle
    // keep-alive connection. Later requests receive their own hint.
    var arrival = first
    defer {
      if let arrival { nativeReads.abandon(arrival) }
      conn.cancel()
    }
    guard connections.accept(conn) else { return }
    defer { connections.remove(conn) }
    let io = HTTP(conn)
    do {
      for index in 0..<LoopbackConnections.limit {
        let request = try await io.headers()
        let fields = request.fields
        io.reusable =
          index + 1 < LoopbackConnections.limit
          && io.canReuse(fields, webDAV: image == nil)
        guard connections.received(conn, reusable: io.reusable) else { return }
        guard let port = listener.port, fields["host"] == "127.0.0.1:\(port.rawValue)",
          fields["origin"] == nil, fields["sec-fetch-site"] == nil
        else { throw Failure(L("Acesso recusado."), 403) }
        if let image {
          guard request.target == route + "/Mountly.dmg" else {
            throw Failure(L("Acesso recusado."), 403)
          }
          do { try await image.serve(io, headers: fields, storage: storage) } catch {
            connections.failed(error)
            throw error
          }
        } else {
          if index > 0 { arrival = nativeReads.arriving() }
          await serveDAV(io, request: request, arrival: arrival)
          #if DEBUG
            if let observe = testObserver.withLock({ $0 })?.response,
              fields["authorization"] == authorization,
              let path = try? parse(request.target)
            {
              let controls = [
                "range", "if-range", "if-modified-since", "if-none-match", "if-match",
                "if-unmodified-since",
              ]
              var observed = controls.filter { fields[$0] != nil }
              // Only a presence bit from the synthetic PUT is useful. Do not
              // hand the observer arbitrary field names or values.
              if request.method == "PUT", Self.carriesFileDate(fields.keys) {
                observed.append("file-date")
              }
              let flags = observed.joined(separator: "|")
              observe(path, request.method, io.testStatus, flags, io.testSends)
            }
          #endif
          if let ticket = arrival { nativeReads.abandon(ticket) }
          arrival = nil
        }
        guard io.readyForNext, connections.watchInput(conn) else { return }
      }
    } catch {
      io.reusable = false
      if !io.sent, !(error is NWError) {
        if image == nil && io.method == "PUT" { writes.report(error, attempt: .init()) }
        try? await io.respond((error as? Failure)?.status ?? 500)
      }
    }
  }

  /// Recheck authentication, path, version and session for every request.
  /// Never share a write attempt or a receipt with the following request.
  private func serveDAV(
    _ io: HTTP, request: HTTP.Request, arrival: NativeReadFlights.Ticket?
  ) async {
    var upload = FinderWrites.Attempt()
    var changingMember: FinderPackageSave?
    var activeRead: (path: String, stamp: Storage.ReadStamp, attributes: Bool)?
    var nativeGET = false
    var checkedProbe = false
    do {
      let h = request.fields
      guard h["authorization"] == authorization else {
        try await io.respond(401, ["WWW-Authenticate": "Basic realm=\"Mountly\""])
        return
      }
      let webDAVFS = h["user-agent"]?.hasPrefix("WebDAVFS/") == true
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
      let nativeRead =
        (request.method == "GET" || request.method == "HEAD")
        && (webDAVFS || attachment.withLock { $0 != nil })
      nativeGET = request.method == "GET" && nativeRead
      let visible = try parse(request.target)
      let browsing = ["PROPFIND", "GET", "HEAD"].contains(request.method)
      if !browsing, pages.contains(visible) {
        throw Failure(L("Somente leitura."), 403)
      }
      if request.method == "PUT" { upload.path = visible }
      let conditions = try HTTPConditions(h)
      let body = try HTTP.Body(h, upload: request.method == "PUT")
      if webDAVFS, request.method == "PUT", body.size != 0 { upload.unfinished = body }
      let reader = request.method == "GET" ? storage.readStamp : nil
      let readSession = reader?.generation ?? storage.sessionGeneration
      let inspection = request.method == "PROPFIND" && webDAVFS && write && h["depth"] == "0"
        && storage.profile.protectFinderDeletes == true && !visible.isEmpty && h["if"] == nil
        && !conditions.needsCurrentEntry ? ContinuousClock.now : nil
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
        checkedProbe = request.method == "PROPFIND"
      }
      var confirmedRevision: S3ReadRevision?
      func requestedEntry() async throws -> Entry {
        if let page = result.page { return page }
        if conditions.needsCurrentEntry {
          let current = try await storage.conditionalRead(path, session: readSession)
          confirmedRevision = current.revision
          return current.entry
        }
        return try await storage.stat(path, browsing: true, session: readSession)
      }
      switch request.method {
      case "PROPFIND":
        // Only the native, unconditional, depth-zero root metadata probe
        // can use this hint. A real entry, listing, content request, write
        // or conditional lookup must follow the usual resolution path.
        if h["depth"] == "0", webDAVFS,
          h["if"] == nil, !conditions.needsCurrentEntry, storage.nativeRootProbeAbsent(visible)
        {
          try storage.checkReadSession(readSession)
          try await io.respond(404, ["Cache-Control": "no-store"])
          return
        }
        let generation = readSession
        let checkpoint = write ? writes.checkpoints.value(path, session: generation) : nil
        let e: Entry
        if let checkpoint { e = checkpoint.entry } else { e = try await requestedEntry() }
        try conditions.require(e)
        let formatter = io.responseDate
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
        xml += properties(visible, e, formatter, native: webDAVFS)
        if checkpoint == nil {
          versions?.observe(path, e, session: generation)
          if let inspection, !e.directory, e.size == 0, path.utf8.elementsEqual(visible.utf8) {
            await writes.inspectedEmpty(path, entry: e, session: generation, since: inspection)
          }
        }
        var children = [Entry]()
        if e.directory && h["depth"] != "0" {
          if let slice = result.items {
            children = Array(slice)
          } else {
            let items = try await storage.finderDirectory(path, pages: pages)
            children = pages.entries(items)
            if write, let saved = writes.checkpoints.saveFolder(path, session: generation) {
              children = try await saved.visible(children, on: storage, session: generation)
            }
            for marker in write ? writes.checkpoints.children(of: path, session: generation) : []
            where !children.contains(where: { $0.name == marker.name }) {
              children.append(marker)
            }
          }
        }
        try storage.checkReadSession(generation)
        let stream = children.count > 512
        if stream { try await io.startListing() }
        for child in children {
          versions?.observe(path.appendingRemote(child.name), child, session: generation)
          xml += properties(visible.appendingRemote(child.name), child, formatter, native: webDAVFS)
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
        let checkpoint = write ? writes.checkpoints.value(path, session: token) : nil
        // A failed AppleDouble continuation can go unnoticed by the
        // caller. Route the warning even if the fresh lookup itself fails.
        // An arbitrary file starting with "._" is not enough evidence.
        if let reader, tracked, webDAVFS, checkpoint == nil, let validator = h["if-range"],
          let raw = h["range"], raw.hasPrefix("bytes="), raw.hasSuffix("-"),
          let document = FinderAtomicCompanion.main(path),
          let date = nativeReads.attributeDate(path, session: token),
          validator == io.responseDate.string(from: date)
        {
          activeRead = (document, reader, true)
        }
        let e: Entry
        if let checkpoint { e = checkpoint.entry } else { e = try await requestedEntry() }
        try storage.checkReadSession(token)
        var fields = [
          "Accept-Ranges": "bytes", "Content-Type": "application/octet-stream",
          "Last-Modified": io.responseDate.string(from: e.modified),
        ]
        if !e.etag.isEmpty { fields["ETag"] = e.etag }
        if e.directory && request.method == "GET" { throw Failure(L("Pasta."), 405) }
        // WebDAVFS revalidates a completed download with a date alone.
        // The remote can reuse or restore that second for different
        // bytes. A 304 would let the Mac keep the old body. An explicit
        // If-None-Match still takes precedence. Dated resumes below
        // require independent proof of the entire representation.
        if try conditions.notModified(e, allowDate: !nativeRead) {
          try await io.respond(304, fields)
          return
        }
        let sentRange = request.method == "GET" ? h["range"] : nil
        let nativeRange = sentRange != nil && nativeGET
        let requested: String?
        var datedResume = false
        if let raw = sentRange, raw.prefix(6).lowercased() == "bytes=", conditions.permitsRange(e) {
          requested = raw.hasPrefix("bytes=") ? raw : "bytes=" + raw.dropFirst(6)
        } else if tracked, webDAVFS, checkpoint == nil,
          let raw = sentRange, raw.hasPrefix("bytes="), raw.hasSuffix("-"),
          let validator = h["if-range"], validator == fields["Last-Modified"]
        {
          // WebDAVFS may reopen an incomplete local file using a date.
          // Only a verified digest of the entire earlier GET allows this
          // suffix. HTTPConditions never treats a date as a strong tag.
          requested = raw
          datedResume = true
        } else {
          // A full 200 in place of a native range would start at the wrong byte.
          if nativeRange {
            if activeRead?.attributes == true { throw Failure(L("Destino modificado."), 412) }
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
        if checkpoint == nil { versions?.observe(path, e, session: token) }
        if requested != nil {
          fields["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound-1)/\(e.size)"
        }
        let status = requested == nil ? 200 : 206
        if let checkpoint {
          let data =
            request.method == "GET"
            ? checkpoint.bytes.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)) : Data()
          try await io.respond(status, fields, data, length: range.count)
          complete = true
          return
        }
        // Hash while delivering the data, never under the shared lock.
        // Listing a folder is not proof of which document an editor read.
        var receipt =
          request.method == "GET" && (nativeGET || storage.profile.kind == .dav)
          ? writes.versions?.beginRead(path, e, range: range, session: token) : nil
        defer {
          if let receipt { writes.versions?.endRead(receipt, success: complete) }
        }
        if let reader, !range.isEmpty {
          if activeRead == nil { activeRead = (path, reader, false) }
          // Demo's virtual 100 GiB of zeros have no upstream dependency.
          if tracked {
            #if DEBUG
              testObserver.withLock { $0 }?.read?(e.size, range, requested != nil)
            #endif
            try await nativeReads.send(
              io, storage: storage, path: path, entry: e, range: range,
              stamp: reader, status: status, fields: fields, ticket: ticket, receipt: &receipt,
              datedResume: datedResume, revision: confirmedRevision)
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
            storage.readActivity.received(
              path, at: start, count: initial.count, epoch: reader.epoch)
            start = Int64(initial.count)
          }
          var delivered = start
          try await storage.consume(
            path, entry: e, range: start..<range.upperBound, browsing: true, session: token
          ) { data in
            try storage.checkReadSession(token)
            let probe = !io.sent && start == 0 && range.count >= 2 << 20 && !e.versioned
            if !io.sent { try await io.respond(status, fields, length: range.count) }
            try await io.send(data)
            receipt?.received(data)
            storage.readActivity.received(
              path, at: delivered, count: data.count, epoch: reader.epoch)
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
        if request.method != "UNLOCK", writes.checkpoints.protectsPackage(path) {
          throw Storage.deleteBlocked
        }
        if request.method != "UNLOCK", path.utf8.contains(UInt8(ascii: "(")),
          let package = writes.checkpoints.stagedPackage(at: parent(path))
        {
          changingMember = package
          guard package.session == readSession, webDAVFS,
            ["PUT", "LOCK"].contains(request.method)
          else { throw FinderDocumentSave.packageRefused }
        }
        if path.remoteParts.contains(where: {
          [".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd"].contains($0)
        }) {
          // Finder writes folder layout metadata during ordinary copies.
          // Still refuse it explicitly, but never report that refusal as
          // a document save failure or replace a real recovery warning.
          if request.method == "PUT", path.remoteName == ".DS_Store", webDAVFS {
            try? await io.refuse(403, unfinished: upload.unfinished, connections: connections)
            return
          }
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
          try await writes.lock(io, path: path, headers: h, native: webDAVFS, session: readSession)
        case "UNLOCK":
          try await writes.unlock(io, path: path, headers: h, session: readSession)
        case "PUT":
          #if DEBUG
            testObserver.withLock { $0 }?.upload?(path, body.size)
          #endif
          if webDAVFS && body.size == nil {
            upload.writeRefresh = attachment.withLock { $0?.writeRefresh }
          }
          try await writes.put(
            io, path: path, headers: h, native: webDAVFS, session: readSession,
            conditions: conditions, body: body, expectsContinue: expectsContinue, attempt: &upload)
        case "MKCOL":
          try await writes.makeDirectory(
            path, native: webDAVFS, session: readSession, conditions: conditions)
          try await io.respond(201)
        case "DELETE":
          try await writes.delete(
            io, path: path, headers: h, native: webDAVFS, session: readSession,
            conditions: conditions)
        case "MOVE":
          let dest = try parse(h["destination"] ?? "")
          guard !pages.contains(dest) else { throw Failure(L("Somente leitura."), 403) }
          try await writes.move(
            io, path: path, to: dest, headers: h, session: readSession, conditions: conditions)
        default: throw Failure(L("Operação indisponível."), 405)
        }
      }
    } catch {
      changingMember?.invalidate()
      let status = (error as? Failure)?.status ?? 500
      // The Finder probes optional metadata frequently. An absent
      // item is a complete, empty reply only after validating the path
      // and consuming its whole PROPFIND. Never reuse a failed stream.
      if status != 404 || !checkedProbe || io.sent { io.reusable = false }
      if let activeRead {
        storage.readActivity.failed(
          activeRead.path, error: error, attributes: activeRead.attributes,
          epoch: activeRead.stamp.epoch)
      }
      if io.method == "PUT" { writes.report(error, attempt: upload) }
      if !io.sent {
        // WebDAVFS retries 503 on open in a tight loop. Return one failed
        // dependency to the caller and preserve the original cause above.
        let dependency = nativeGET && (500...599).contains(status) && status != 507
        if let unfinished = upload.unfinished {
          try? await io.refuse(status, unfinished: unfinished, connections: connections)
        } else {
          try? await io.respond(dependency ? 424 : status)
        }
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
  private func properties(
    _ path: String, _ e: Entry, _ date: DateFormatter, native: Bool
  ) -> String {
    let href =
      route + "/" + path.remoteParts.map(escape).joined(separator: "/")
      + (e.directory && !path.isEmpty ? "/" : "")
    let type = e.directory ? "<D:collection/>" : ""
    let size = e.directory ? "" : "<D:getcontentlength>\(e.size)</D:getcontentlength>"
    let tag = e.etag.isEmpty ? "" : "<D:getetag>\(e.etag.xml)</D:getetag>"
    // With no creationdate WebDAVFS exposes a zero birth time. Finder
    // persists that value even on a local copy. Project the known revision
    // time for this client only. Never feed the fallback back into Entry.
    let birth =
      native && e.modified.timeIntervalSince1970 > 0 && e.modified < .distantFuture
      ? "<D:creationdate>\(e.modified.ISO8601Format())</D:creationdate>" : ""
    return
      "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype>\(type)</D:resourcetype>\(size)\(tag)\(birth)<D:getlastmodified>\(date.string(from:e.modified))</D:getlastmodified><D:displayname>\(e.name.xml)</D:displayname></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
  }
}
extension String {
  fileprivate var xml: String {
    replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }
}
