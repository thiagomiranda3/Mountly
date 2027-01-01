import CMount
import CoreGraphics
import Foundation

final class Remote {
  #if DEBUG
    var onDirectoryPage: (@Sendable (Data, [Entry]?, Bool) -> Void)?
    var onWriteStage: (@Sendable (String) -> Void)?
    var beforeFTPCommand: (@Sendable (String) throws -> Void)?
    var beforePublish: (@Sendable (String) throws -> Void)?
  #endif
  let account: Account
  var p: Profile { account.profile }
  var handle: OpaquePointer?
  // Scoped to a read on the owning serial queue. A directory may need
  // several calls before it can yield even one authoritative result.
  var readSession: Storage.ReadSession?
  private var cloudClient: (any CloudReader)?
  func cloud() throws -> any CloudReader {
    if let cloudClient { return cloudClient }
    if account.usesDropboxAPI {
      let client = try DropboxReader(account)
      cloudClient = client
      return client
    }
    #if DEBUG
      let client = try account.fixtureRemote ?? Rclone(account: account)
      guard client.profile == p else { throw Failure(L("Protocolo incompatível.")) }
    #else
      let client = try Rclone(account: account)
    #endif
    try client.verify(session: readSession)
    cloudClient = client
    return client
  }
  var requests = 0
  var readBytes: Int64 = 0
  var progress: (@Sendable (Int64) -> Void)?
  private var lastReport = ContinuousClock.now
  private var reported: Int64 = 0
  private var startedUpload = false
  private func report(_ bytes: Int64) {
    if bytes > reported && lastReport.duration(to: .now) >= .milliseconds(200) {
      reported = bytes
      lastReport = .now
      progress?(bytes)
    }
  }
  func track(_ action: (@Sendable (Int64) -> Void)?) {
    reported = 0
    startedUpload = false
    progress = action
  }
  let health: TransportHealth
  init(_ account: Account, health: TransportHealth = TransportHealth()) {
    var account = account
    if account.profile.awsProfile != nil, account.awsSession == nil {
      account.awsSession = AWSSession()
    }
    self.account = account
    self.health = health
  }
  deinit { disconnect() }
  func disconnect() {
    cloudClient = nil
    channel_free(handle)
    handle = nil
  }

  // A transport can stop after a fraction of a range. The last Data
  // slice owns the entire mapping, including its unused tail. Neither
  // the channel nor its next request is involved in releasing it.
  static func takeResponse(
    _ address: UnsafeMutableRawPointer?, count: Int, mappingLength: Int,
    unmap: @escaping @Sendable (UnsafeMutableRawPointer, Int) -> Void = {
      _ = munmap($0, $1)
    }
  ) -> Data {
    guard let address else { return Data() }
    if count == 0 {
      if mappingLength == 0 { free(address) } else { unmap(address, mappingLength) }
      return Data()
    }
    let release: Data.Deallocator =
      mappingLength == 0
      ? .free : .custom { base, _ in unmap(base, mappingLength) }
    return Data(bytesNoCopy: address, count: count, deallocator: release)
  }

  enum ExpectedResponse { case created, empty, davIdentity }

  @discardableResult
  func call(
    _ url: String, method: String = "GET", headers: [String] = [], quote: [String] = [],
    start: Int64 = 0, count: Int = 0, upload: URL? = nil, snapshot: UploadSnapshot? = nil,
    partOffset: Int64 = 0,
    partSize: Int64 = 0, fullSize: Int64 = -1, pipe: ReadPipe? = nil, version: String? = nil,
    listing: Bool = false, probe: EditorProbe? = nil,
    restoration: Bool = false, catalog: CatalogTransfer? = nil,
    catalogItem: Bool = false, checkLock: Bool = false, proof: DigestTransfer? = nil,
    versionRead: VersionRead? = nil, expectedResponse: ExpectedResponse? = nil
  ) throws -> Data {
    try readSession?.check()
    if p.kind.usesFTP && (upload != nil || snapshot != nil || !quote.isEmpty) {
      try p.requireFTPConfirmation()
      guard !p.readOnly else { throw Failure(L("Somente leitura."), 403) }
    }
    if let versionRead {
      guard p.kind == .s3, method == "GET" || method == "HEAD", upload == nil,
        quote.isEmpty, !listing, !restoration, !catalogItem, pipe == nil, proof == nil,
        catalog == nil
      else { throw Failure(L("Operação indisponível."), 405) }
      try versionRead.check()
    }
    if let proof {
      guard method == "GET", start == 0, count > 0, count == proof.expected,
        fullSize == Int64(count), pipe == nil, catalog == nil, !catalogItem, !listing,
        upload == nil, quote.isEmpty, !restoration, p.kind.usesRename || p.kind.web
      else { throw Failure(L("Operação indisponível."), 405) }
      // S3 streaming here is limited to an independent read of one pinned object.
      // An ordinary or historical writer cannot opt into this code path.
      if p.kind == .s3 {
        guard readSession != nil, let version, version.utf8.count > 2,
          Entry(name: "", etag: version).versioned, headers.count == 1,
          headers[0].utf8.elementsEqual(("If-Match: " + version).utf8)
        else { throw Failure(L("Operação indisponível."), 405) }
      }
    }
    if let snapshot {
      guard upload != nil, snapshot.descriptor >= 0 else { throw UploadSnapshot.changed }
    }
    if handle == nil { handle = channel_create() }
    guard let h = handle else { throw Failure(L("Falha ao iniciar o transporte.")) }
    let sftp = p.kind == .sftp
    let region = p.kind == .s3 ? p.region : ""
    let keys: AWSSession.Keys?
    if p.awsProfile != nil {
      guard let session = account.awsSession, url.hasPrefix("https://" + p.endpoint + "/") else {
        throw Failure(L("Destino modificado."), 412)
      }
      keys = try session.resolve(p)
    } else {
      #if DEBUG
        if let fixture = account.fixtureSession {
          guard p.kind == .s3, p.host == "127.0.0.1", p.allowPlain,
            url.hasPrefix("http://127.0.0.1:" + String(p.port) + "/mountly-test/")
          else { throw Failure("Expected a disposable local STS fixture", 412) }
          keys = try fixture(url, start)
        } else {
          keys = nil
        }
      #else
        keys = nil
      #endif
    }
    // Credential resolution may itself have waited across a network change.
    if keys != nil {
      try readSession?.check()
      try versionRead?.check()
    }
    channel_config(
      h, url, keys?.user ?? p.user, keys?.secret ?? account.secret, sftp ? p.knownFile : "",
      sftp ? p.privateKeyFile : "", region,
      p.kind.protectedFTP ? 1 : 0, Int64(p.bandwidth) * 1024)
    if catalogItem && sftp { channel_request_file_time(h) }
    if let probe {
      guard listing, upload == nil, count == 0, quote.isEmpty, !catalogItem, catalog == nil,
        headers.isEmpty
      else { throw Failure(L("Operação indisponível."), 405) }
      try probe.prepare(h, provider: p.kind, method: method)
    } else if method == "PROPFIND" {
      guard p.kind == .dav, upload == nil, snapshot == nil, count == 0, quote.isEmpty,
        headers.contains(catalogItem ? "Depth: 0" : "Depth: 1")
      else { throw Failure(L("Operação indisponível."), 405) }
      guard !checkLock || catalogItem else { throw Failure(L("Operação indisponível."), 405) }
      channel_propfind(h, checkLock ? DAV_FILE_LOCK : DAV_ENTRY_METADATA)
    }
    var all = headers
    if p.kind == .s3 {
      let token = keys?.token ?? account.token
      if !token.isEmpty { all.append("x-amz-security-token: " + token) }
      if keys != nil {
        all.append("x-amz-expected-bucket-owner: " + p.user)
        if headers.contains(where: { $0.hasPrefix("x-amz-copy-source:") }) {
          all.append("x-amz-source-expected-bucket-owner: " + p.user)
        }
      }
      if upload != nil { all.append("x-amz-content-sha256: UNSIGNED-PAYLOAD") }
    }
    for header in all {
      guard header.rangeOfCharacter(from: .controlCharacters) == nil else {
        throw Failure(L("Cabeçalho inválido."))
      }
      channel_header(h, header)
    }
    for command in quote { channel_quote(h, command) }
    var status = 0
    var size = 0
    var mappingLength = 0
    var ptr: UnsafeMutablePointer<UInt8>?
    requests += 1
    if upload != nil, method != "POST", let progress {
      // Exclude comparisons, directory lookups and multipart negotiation
      // from the transfer rate. Start only on the first actual body.
      if !startedUpload {
        startedUpload = true
        lastReport = .now
        progress(0)
      }
      channel_progress(
        h,
        { context, bytes in
          if let context {
            Unmanaged<Remote>.fromOpaque(context).takeUnretainedValue().report(bytes)
          }
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    if p.kind.web, let expected = pipe?.version ?? version, !expected.isEmpty {
      channel_expected_etag(h, expected, 1)
    }
    if let catalog {
      guard pipe == nil, upload == nil, count == 0, listing,
        (p.kind == .dav && method == "PROPFIND") || (p.kind.usesRename && method == "GET")
      else { throw Failure(L("Operação indisponível."), 405) }
      channel_reader(h, CatalogTransfer.receiver, Unmanaged.passUnretained(catalog).toOpaque(), -1)
    } else if let proof {
      channel_reader(
        h, DigestTransfer.receiver, Unmanaged.passUnretained(proof).toOpaque(),
        p.kind.web ? fullSize : -1)
    } else if let pipe {
      channel_reader(
        h, ReadPipe.receiver, Unmanaged.passUnretained(pipe).toOpaque(), p.kind.web ? fullSize : -1)
    } else if p.kind.web && count > 0 {
      channel_reader(h, nil, nil, fullSize)
    }
    defer { withExtendedLifetime((pipe, catalog, snapshot, proof)) {} }
    let started = ContinuousClock.now
    // A snapshot must never fall back to reopening a changed source path.
    let sourcePath = snapshot == nil ? (upload?.path ?? "") : ""
    let ftpToEnd =
      p.kind.usesFTP && method == "GET" && upload == nil && count > 0
      && fullSize >= Int64(count) && start == fullSize - Int64(count)
    // Only reads scoped by Storage.readTurn or a historical download.
    // Uploads may also use GET as their default method; SFTP commands
    // can use HEAD. Never interrupt a mutation or a separate stream here.
    let bufferedRead =
      upload == nil && snapshot == nil && quote.isEmpty
      && pipe == nil && catalog == nil && proof == nil && !restoration
      && (method == "GET" || method == "HEAD" || method == "PROPFIND")
    let responseLimit: Int
    if expectedResponse == .empty {
      responseLimit = 1024
    } else if catalogItem || probe?.bounded == true {
      responseLimit = 64 << 10
    } else if catalog != nil {
      responseLimit = CatalogTransfer.limit + (1 << 20)
    } else {
      responseLimit = count > 0 ? max(count, 16384) : 32 << 20
    }
    // A retained original can also stall before its first body callback.
    // Only an independent read has a readSession. Writer-side proofs do not.
    let watched = bufferedRead || (proof != nil && p.kind.web) ? readSession : nil
    let rc = ReadWaiters.run(
      h, session: versionRead?.session ?? watched,
      control: versionRead?.control ?? watched?.control, pipe: pipe
    ) {
      channel_run(
        h, method, sourcePath, snapshot?.descriptor ?? -1,
        start, Int64(count), ftpToEnd ? 1 : 0, partOffset, partSize,
        responseLimit, &status, &ptr, &size, &mappingLength)
    }
    let duration = started.duration(to: .now)
    let metrics = channel_last_metrics(h)
    let operation = TransportHealth.Operation(
      method: method, upload: upload != nil, listing: listing,
      copy: p.kind == .s3 && headers.contains { $0.hasPrefix("x-amz-copy-source:") },
      command: quote.first)
    var outcome = pipe?.active == false ? TransportHealth.Outcome.cancelled : .failure
    defer {
      health.record(
        operation, outcome, firstByte: metrics.first_byte_us, received: metrics.downloaded,
        sent: metrics.uploaded, duration: duration,
        timing: .init(
          lookup: metrics.lookup_us, connected: metrics.connect_us,
          ready: metrics.ready_us, fresh: metrics.connections > 0))
    }
    channel_progress(h, nil, nil)
    // Take ownership before any cancellation or HTTP error can throw.
    let response = Self.takeResponse(ptr, count: size, mappingLength: mappingLength)
    // The callback is detached by channel_run before this final check.
    do {
      try versionRead?.check()
      try readSession?.check()
    } catch {
      outcome = .cancelled
      if rc != 0 { disconnect() }
      throw error
    }
    if let keys, status == 401 || status == 403 { account.awsSession?.rejected(keys) }
    if rc != 0 {
      let initialReset =
        p.kind == .implicitFTPS && bufferedRead && listing && !catalogItem
        && method == "GET" && count == 0 && status == 0 && size == 0
        && channel_implicit_ftps_reset(h, rc) != 0
      if p.kind.web, (200..<300).contains(status), channel_interrupted(rc) == 0,
        let expected = pipe?.version ?? version,
        !expected.isEmpty, !String(cString: channel_etag(h)).utf8.elementsEqual(expected.utf8)
      {
        disconnect()
        throw Failure(L("O servidor não confirmou a versão escolhida."), 502)
      }
      // Retire broken sessions. The next user request may reconnect, but a
      // failed publication is never automatically replayed.
      disconnect()
      if let error = catalog?.failure ?? proof?.failure {
        if error is CancellationError { outcome = .cancelled }
        throw error
      }
      if !initialReset, let error = p.kind.ftpsFailure(rc) { throw error }
      if catalogItem && (rc == 23 || (p.kind.usesFTP && [500, 501, 502, 504].contains(status))) {
        throw CatalogItem.unsupported
      }
      // Discard the entire buffered LIST on an early completion, a
      // reset before the first byte or an abort after valid rows. Only the
      // read-only caller can decide whether to query a new connection.
      if bufferedRead && listing && !catalogItem && p.kind.usesFTP,
        method == "GET", count == 0, channel_ftp_incomplete_list(rc, status, size) != 0
      {
        #if DEBUG
          if readSession != nil { onWriteStage?("directoryListInterrupted") }
        #endif
        throw Failure(incompleteFTPList: L("Listagem incompleta."))
      }
      if rc == 60 && sftp { throw Failure(L("Verifique a identidade SSH em known_hosts."), 403) }
      if rc == 67 && sftp {
        throw Failure(
          p.key.isEmpty
            ? L("Login SFTP recusado. Confira o usuário e a senha.")
            : L(
              "Login SFTP com chave recusado. Confira o usuário, a permissão no servidor, o formato da chave e a frase de proteção."
            ),
          403)
      }
      // CURLE_SSH is ambiguous. An unconfirmed upload can leave both
      // an empty Finder destination and a remote stage. Report the risk
      // without guessing how many bytes reached the server or retrying.
      if sftp, upload != nil, rc == 79 || channel_interrupted(rc) != 0 {
        throw Failure(
          L("O SFTP não confirmou o envio. O arquivo no servidor pode estar vazio ou incompleto."), 502,
          interrupted: channel_interrupted(rc) != 0)
      }
      // A consumer closing a preview is not a source interruption.
      // Never infer that a command, upload or write verification can retry.
      let shortStream = sftp && method == "GET" && !listing && upload == nil && quote.isEmpty
        && pipe?.active == true
        && channel_short_sftp_stream(rc, Int64(pipe?.received ?? 0), Int64(count)) != 0
      throw Failure(
        String(cString: channel_error(rc)), rc == 78 ? 404 : 502,
        interrupted: channel_interrupted(rc) != 0 || initialReset || shortStream)
    }
    if p.kind.web {
      if p.kind == .dav && status == 423 { throw DAVLockState.lockedFailure }
      if status == 412 {
        throw Failure(
          L(
            "O servidor recusou a operação porque uma condição mudou. Confira a origem e o destino."
          ), 412)
      }
      if restoration {
        guard p.kind == .s3, method == "POST", url.contains("?restore=&versionId="),
          status == 202 || status == 200
        else { throw Failure(L("Publicação não confirmada."), 502) }
      } else if (status == 207 && method != "PROPFIND") || status == 202 {
        throw Failure(L("Publicação não confirmada."), 502)
      }
      guard (200..<300).contains(status) else {
        throw Failure(String(format: L("O servidor respondeu HTTP %d."), status), status)
      }
      if expectedResponse == .empty && (status != 200 || size != 0) {
        throw BatchNameFolder.changed
      }
      if expectedResponse == .davIdentity {
        guard p.kind == .dav, method == "HEAD", status == 200, size == 0,
          version?.isEmpty == false, fullSize >= 0, channel_identity_coding(h) != 0,
          channel_lacks_header(h, "Transfer-Encoding") != 0,
          let length = channel_unique_header(h, "Content-Length"),
          String(cString: length) == String(fullSize)
        else { throw FinderVersions.missing }
      }
      if expectedResponse == .created && status != 201 {
        throw Failure(L("Confira os dois nomes no servidor antes de repetir."), 502)
      }
      // A syntactically valid XML subset must never become an authoritative
      // directory, version history or multipart inventory.
      if method == "PROPFIND" || listing {
        let expected = method == "PROPFIND" ? 207 : 200
        guard status == expected, channel_no_content_range(h) != 0 else {
          throw Failure(L("Listagem incompleta."), 502)
        }
      } else if (status == 206 && count == 0)
        || (status != 206 && channel_no_content_range(h) == 0)
      {
        throw Failure(L("Resposta parcial inesperada."), 502)
      }
      if count > 0 && status != 206 && !(status == 200 && start == 0 && size == count) {
        throw Failure(L("Servidor sem leitura parcial."), 502)
      }
    }
    // Preserve a real 412 or other refusal above. Only an otherwise
    // successful request can advance to verification, another part, or a
    // rename. A peer may respond before accepting the complete body.
    if upload != nil {
      let expected = partSize > 0 ? partSize : (snapshot?.size ?? metrics.upload_length)
      guard metrics.upload_length == expected, metrics.uploaded == expected else {
        throw Failure(L("Publicação não confirmada."), 502)
      }
    }
    try catalog?.complete(count: size)
    do {
      try proof?.complete(count: size)
    } catch is CancellationError {
      outcome = .cancelled
      throw CancellationError()
    }
    // Flush the last sample even on a fast transfer. A completed body
    // still needs server-side checks and the final content comparison.
    if upload != nil, method != "POST", let progress {
      let (sent, overflow) = partOffset.addingReportingOverflow(metrics.uploaded)
      if !overflow && sent > reported {
        reported = sent
        lastReport = .now
        progress(sent)
      }
    }
    outcome = .success
    return response
  }

  func bucketPage(
    _ path: String, token: String, limit: Int? = nil, requirePrefix: Bool = false,
    flat: Bool = false
  )
    throws -> ([Entry], String)
  {
    let raw = try p.path(path)
    return try bucketListing(
      raw.isEmpty ? "" : raw + "/", token: token, limit: limit,
      requirePrefix: requirePrefix, mode: flat ? .recursive : .directory)
  }

  /// An exact-key probe is not a directory page and never enters the cache.
  func publishedObject(_ path: String) throws -> Entry {
    guard p.kind == .s3, let name = path.remoteName,
      let entry = try bucketListing(
        p.path(path), token: "", limit: 1, requirePrefix: true, mode: .object
      ).0.first, entry.name.utf8.elementsEqual(name.utf8)
    else { throw FolderComparison.changed }
    return entry
  }

  /// One bounded LIST, never an authority for absence or an input to the
  /// mounted directory cache. An empty marker alone has no visible children.
  func checkS3Connection() throws -> ConnectionResult {
    guard p.kind == .s3 else { throw Failure(L("Protocolo incompatível.")) }
    let root = try p.path("")
    let (items, cursor) = try bucketListing(
      root.isEmpty ? "" : root + "/", token: "", limit: 1, requirePrefix: false, mode: .probe)
    guard cursor.utf8.count <= 8192 else { throw Failure(L("Listagem incompleta ou ambígua.")) }
    if items.isEmpty && cursor.isEmpty { return root.isEmpty ? .emptyBucket : .emptyPrefix }
    _ = try Listing.checked(items, in: "")
    return .available
  }

  // An entire vault accounts for every physical key, including a
  // zero-byte marker at the root that a normal directory would hide.
  func vaultPage(_ root: String, token: String, limit: Int) throws -> ([Entry], String) {
    guard p.kind == .s3, validComponent(root), (1...1000).contains(limit) else {
      throw FolderComparison.changed
    }
    return try bucketListing(
      p.path(root) + "/", token: token, limit: limit, requirePrefix: false, mode: .vault)
  }

  private enum ListingMode { case directory, recursive, object, probe, vault }

  private func bucketListing(
    _ prefix: String, token: String, limit: Int?, requirePrefix: Bool, mode: ListingMode
  ) throws -> ([Entry], String) {
    let flat = mode == .recursive || mode == .object || mode == .vault
    var base = p
    base.root = ""
    let endpoint = try base.url("", directory: true)
    var params = flat ? ["list-type=2"] : ["delimiter=%2F", "list-type=2"]
    if !token.isEmpty { params.insert("continuation-token=" + escape(token), at: 0) }
    if let limit { params.append("max-keys=" + String(limit)) }
    params.append("prefix=" + escape(prefix))
    let data = try call(
      endpoint + "?" + params.joined(separator: "&"), listing: true,
      probe: mode == .probe ? .s3 : nil)
    #if DEBUG
      var decoded: [Entry]?
      defer {
        if !flat { onDirectoryPage?(data, decoded, token.isEmpty) }
      }
    #endif
    let result = try Listing.s3(
      data, prefix: prefix, requirePrefix: requirePrefix, token: token, limit: limit,
      flat: flat, exactObject: mode == .object, bucket: p.bucket, rejectPrefixMarker: mode == .vault
    )
    #if DEBUG
      decoded = result.0
    #endif
    return result
  }

  func catalogBody(_ path: String, keepFree: Int64, check: @escaping () throws -> Void) throws
    -> CatalogBody
  {
    guard p.usesLargeCatalog, p.kind != .s3 else { throw Failure(L("Operação indisponível."), 405) }
    let endpoint = try p.url(path, directory: true)
    let dav = p.kind == .dav
    guard let url = URL(string: endpoint) else { throw Failure(L("Caminho inválido."), 400) }
    try check()
    let transfer = try CatalogTransfer(base: dav ? url : nil, keepFree: keepFree, check: check)
    try call(
      endpoint, method: dav ? "PROPFIND" : "GET", headers: dav ? ["Depth: 1"] : [], listing: true,
      catalog: transfer)
    return try transfer.body(clock: dav ? nil : p.listingClock())
  }

  /// A candidate for a conditional GET, never evidence of absence or a
  /// complete folder. Do not put the pages used here into the listing cache.
  func readbackCandidate(_ path: String) throws -> Entry {
    let changed = Failure(L("O destino mudou durante o envio."), 412)
    guard p.kind == .s3, let name = path.remoteName else { throw changed }
    let entries = try bucketDirectory(parent(path), through: name)
    guard let entry = entries.last(where: { $0.name == name }),
      !entry.directory, entry.name.utf8.elementsEqual(name.utf8)
    else { throw changed }
    return entry
  }

  private func bucketDirectory(
    _ path: String, imageBudget: Int? = nil, through target: String? = nil
  ) throws -> [Entry] {
    var entries = [Entry]()
    var next = ""
    var tokens = Set<String>()
    repeat {
      try Task.checkCancellation()
      // Ask for at most one item beyond capacity. A directory marker may
      // consume a slot without adding a file, so follow its continuation.
      let capacity = min(150_000, imageBudget ?? 150_000)
      let probe = capacity - entries.count + 1
      let page = try bucketPage(path, token: next, limit: probe < 1000 ? probe : nil)
      guard page.1.utf8.count <= 8192,
        page.1.isEmpty || (tokens.count <= 150_000 && tokens.insert(page.1).inserted)
      else {
        throw Failure(L("Página repetida."))
      }
      if let imageBudget, imageBudget < 150_000, page.0.count > imageBudget - entries.count {
        throw Compatibility.failure(L("Limite de 200.000 itens no disco."), at: path)
      }
      entries += page.0
      next = page.1
      if entries.count > 150_000 {
        throw Compatibility.failure(
          L("Limite de 150.000 itens por pasta S3."), at: path, network: false)
      }
      if let target, page.0.contains(where: { $0.name == target }) { break }
    } while !next.isEmpty
    return try Listing.checked(entries, in: path)
  }

  func list(_ path: String, imageBudget: Int? = nil) throws -> [Entry] {
    switch p.kind {
    case .drive, .dropbox, .onedrive, .crypt:
      try readSession?.check()
      requests += 1
      let started = ContinuousClock.now
      do {
        let items = try cloud().list(path, remaining: imageBudget, session: readSession)
        health.record(.list, .success, duration: started.duration(to: .now))
        return items
      } catch {
        health.record(.list, .failure, duration: started.duration(to: .now))
        throw error
      }
    case .demo: return try Demo.list(path)
    case .s3: return try bucketDirectory(path, imageBudget: imageBudget)
    case .dav:
      let target = try p.url(path, directory: true)
      return try Listing.dav(
        call(target, method: "PROPFIND", headers: ["Depth: 1"]), base: target, in: path,
        remaining: imageBudget)
    default:
      return try Listing.unix(
        call(p.url(path, directory: true), listing: true), in: path, remaining: imageBudget,
        clock: p.listingClock())
    }
  }
  func read(_ path: String, entry: Entry, at: Int64, count: Int) throws -> Data {
    guard at >= 0, count >= 0, entry.size >= Int64(count), at <= entry.size - Int64(count)
    else { throw Failure(L("Leitura incompleta. Atualize a pasta."), 502) }
    guard count > 0 else { return Data() }
    if p.kind.cloud {
      try readSession?.check()
      requests += 1
      let started = ContinuousClock.now
      do {
        let data = try cloud().read(path, entry: entry, at: at, count: count, session: readSession)
        readBytes += Int64(data.count)
        health.record(
          .get, .success, received: Int64(data.count), duration: started.duration(to: .now))
        return data
      } catch {
        health.record(.get, .failure, duration: started.duration(to: .now))
        throw error
      }
    }
    if p.kind == .demo { return try Demo.read(path, at: at, count: count) }
    let headers = entry.versioned ? ["If-Match: " + entry.etag] : []
    let data = try call(
      p.url(path), headers: headers, start: at, count: count, fullSize: entry.size,
      version: entry.versioned ? entry.etag : nil)
    guard data.count == count else {
      throw Failure(L("Leitura incompleta. Atualize a pasta."), 502)
    }
    readBytes += Int64(data.count)
    return data
  }
  func sshArgument(_ path: String) throws -> String {
    let full = try p.path(path)
    // CURLOPT_QUOTE parses SFTP arguments locally. Escape literal quote
    // and backslash bytes even when followed by a combining character.
    // https://curl.se/libcurl/c/CURLOPT_QUOTE.html
    var argument: [UInt8] = [0x22, 0x2f]
    argument.reserveCapacity(full.utf8.count + 3)
    for byte in full.utf8 {
      if byte == 0x22 || byte == 0x27 || byte == 0x5c { argument.append(0x5c) }
      argument.append(byte)
    }
    argument.append(0x22)
    return String(decoding: argument, as: UTF8.self)
  }
  func sshCommand(_ command: String) throws {
    try call(p.url("", directory: true), method: "HEAD", quote: [command])
  }
  static let multipartThreshold: Int64 = 16 << 20

  func put(
    _ path: String, source: URL, previous: Entry?, snapshot: UploadSnapshot, baseline: Data?,
    locations: WriteLocations? = nil, journalFiles: JournalFiles? = nil,
    recordOriginal: (Int64, Data) throws -> Void = { _, _ in },
    check: () throws -> Void
  ) throws {
    let dest = try p.url(path)
    if p.kind.usesRename || p.kind == .dav {
      try stagedPut(
        path, source: source, previous: previous, snapshot: snapshot, baseline: baseline,
        locations: locations, recordOriginal: recordOriginal, check: check
      )
    } else {
      try check()
      let match =
        try previous.map { "If-Match: " + (try $0.writeValidator(p.kind)) } ?? "If-None-Match: *"
      let length = snapshot.size
      let metadata =
        try p.kind == .s3 ? previous.map { try s3Metadata(dest, matching: $0.etag) } : nil
      let selection = p.uploadClass(replacing: previous != nil)
      let outgoing = metadata?.selecting(selection)
      let headers = outgoing?.writeHeaders ?? selection?.headers ?? []
      try check()
      if p.kind == .s3 && length >= Self.multipartThreshold {
        try multipart(
          dest, source: .file(source, snapshot), length: length, condition: match, path: path,
          metadata: metadata, headers: headers,
          previous: previous, journalFiles: journalFiles, check: check)
      } else {
        #if DEBUG
          try beforePublish?(path)
        #endif
        try check()
        try call(dest, headers: [match] + headers, upload: source, snapshot: snapshot)
        #if DEBUG
          onWriteStage?("published")
        #endif
      }
      if let outgoing {
        try check()
        try confirmMetadata(outgoing, url: dest, etag: nil)
      }
    }
  }
  func mkdir(_ path: String, saving folder: FinderSaveFolder? = nil) throws {
    switch p.kind {
    case .dav: try call(p.url(path, directory: true), method: "MKCOL")
    case .ftp, .ftps, .implicitFTPS: try ftpCommand(["MKD /" + p.path(path)])
    case .sftp: try sshCommand("mkdir " + sshArgument(path))
    case .s3:
      let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try Data().write(to: empty, options: .withoutOverwriting)
      defer { try? FileManager.default.removeItem(at: empty) }
      #if DEBUG
        try beforePublish?(path)
      #endif
      if let folder, folder.path.utf8.elementsEqual(path.utf8) {
        try call(
          p.url(path.appendingRemote(folder.markerName)), headers: ["If-None-Match: *"],
          upload: empty)
        if let handle, let version = try? S3Metadata.publishedVersion(handle) {
          folder.created(version: version)
        }
      } else {
        try call(p.url(path, directory: true), headers: ["If-None-Match: *"], upload: empty)
      }
    default: throw Failure(L("Somente leitura."), 403)
    }
  }
  func delete(_ path: String, entry: Entry, check: () throws -> Void = {}) throws {
    if p.kind == .s3 {
      try deleteS3(path, entry: entry, check: check)
      return
    }
    if p.kind.usesFTP {
      try ftpCommand([(entry.directory ? "RMD /" : "DELE /") + p.path(path)])
      return
    }
    if p.kind == .sftp {
      try sshCommand((entry.directory ? "rmdir " : "rm ") + sshArgument(path))
      return
    }
    let headers =
      entry.directory && entry.etag.isEmpty
      ? [] : ["If-Match: " + (try entry.writeValidator(p.kind))]
    try call(p.url(path, directory: entry.directory), method: "DELETE", headers: headers)
  }
  /// Check source, target and any retained sibling against uncached
  /// listings just before the command. This narrows the race on servers
  /// without compare-and-swap. Never infer absence from a failed SIZE.
  private func checkRename(
    _ source: String, _ dest: String, entry: Entry, preserving saved: Entry?,
    editor: EditorSignal?, check: () throws -> Void
  ) throws {
    try check()
    let changed = Failure(L("O destino mudou durante o envio."), 412)
    guard let name = dest.remoteName,
      let from = source.remoteName,
      from.utf8.elementsEqual(entry.name.utf8)
    else { throw changed }
    let folded = name.uppercased()
    let origin = parent(source)
    let destination = parent(dest)
    let items = try list(origin)
    let received = ContinuousClock.now
    guard items.contains(entry) else { throw changed }
    try check()
    let target = try origin.utf8.elementsEqual(destination.utf8) ? items : list(destination)
    // AppKit can save in a private subfolder. The editor and retained
    // original belong next to the final document, not the temporary.
    if let editor, editor.present(in: target) { throw editor }
    guard saved.map(target.contains) != false,
      !target.contains(where: { $0.name.uppercased() == folded })
    else { throw changed }
    try check()
    guard received.duration(to: .now) < .milliseconds(250) else { throw changed }
  }

  /// One fresh parent listing for a rename, two for a change of parent.
  /// Never walk the subtree or retry an ambiguous MOVE.
  func confirmDirectoryMove(_ source: String, to target: String, check: () throws -> Void) throws {
    try check()
    let origin = parent(source)
    let destination = parent(target)
    let entries = try list(destination)
    try check()
    let prior = try origin.utf8.elementsEqual(destination.utf8) ? entries : list(origin)
    try check()
    guard let leaf = target.remoteName, let old = source.remoteName,
      entries.contains(where: { $0.directory && $0.name.utf8.elementsEqual(leaf.utf8) }),
      !prior.contains(where: { $0.name == old })
    else {
      throw Failure(L("Não foi possível confirmar a mudança da pasta. Confira os dois caminhos."), 502)
    }
  }

  @discardableResult func move(
    _ source: String, _ dest: String, entry: Entry, preserving saved: Entry? = nil,
    editor: EditorSignal? = nil, moveContext: (root: URL, session: Storage.ReadSession)? = nil, check: () throws -> Void = {}
  ) throws -> Entry? {
    switch p.kind {
    case .ftp, .ftps, .implicitFTPS:
      let commands = try ["RNFR /" + p.path(source), "RNTO /" + p.path(dest)]
      try checkRename(source, dest, entry: entry, preserving: saved, editor: editor, check: check)
      #if DEBUG
        try beforeFTPCommand?(dest)
      #endif
      try ftpCommand(commands)
    case .sftp:
      let command = try "rename " + sshArgument(source) + " " + sshArgument(dest)
      try checkRename(source, dest, entry: entry, preserving: saved, editor: editor, check: check)
      try sshCommand(command)
    case .dav:
      var headers = ["Destination: " + (try p.url(dest)), "Overwrite: F"]
      if !entry.directory { headers.append("If-Match: " + (try entry.writeValidator(.dav))) }
      try checkRename(source, dest, entry: entry, preserving: saved, editor: editor, check: check)
      // With Overwrite: F and a freshly vacant destination, only 201
      // confirms a new resource. The transport already forbids replay.
      try call(p.url(source), method: "MOVE", headers: headers, expectedResponse: .created)
    case .s3:
      guard !entry.directory, entry.versioned else {
        throw Failure(L("Mover pastas S3 está desativado."), 403)
      }
      guard let moveContext, moveContext.session.owner.profile.id == p.id else {
        throw S3MoveRecovery.unconfirmed
      }
      return try moveS3(source, to: dest, entry: entry, root: moveContext.root, session: moveContext.session, check: check)
    default: throw Failure(L("Somente leitura."), 403)
    }
    return nil
  }
}

func parent(_ path: String) -> String { path.remoteParent }
enum Demo {
  static let hello = Data(
    "Bem-vindo ao Mountly!\nEste volume de demonstração funciona sem internet.\n".utf8)
  static let pdf: Data = {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 480, height: 320)
    guard let consumer = CGDataConsumer(data: data),
      let context = CGContext(consumer: consumer, mediaBox: &box, nil)
    else { return Data() }
    context.beginPDFPage(nil)
    context.setFillColor(red: 0.08, green: 0.25, blue: 0.52, alpha: 1)
    context.fill(box)
    context.setFillColor(gray: 1, alpha: 1)
    context.move(to: CGPoint(x: 60, y: 65))
    context.addLine(to: CGPoint(x: 190, y: 260))
    context.addLine(to: CGPoint(x: 265, y: 155))
    context.addLine(to: CGPoint(x: 325, y: 220))
    context.addLine(to: CGPoint(x: 420, y: 65))
    context.fillPath()
    context.endPDFPage()
    context.closePDF()
    return data as Data
  }()
  static func list(_ path: String) throws -> [Entry] {
    switch path {
    case "":
      return [
        Entry(name: "Leia-me.txt", size: Int64(hello.count)),
        Entry(name: "Exemplos", directory: true),
      ]
    case "Exemplos":
      return [
        Entry(name: "Montanha.pdf", size: Int64(pdf.count)),
        Entry(name: "100 GiB.bin", size: 100 << 30),
      ]
    default: throw Failure(L("Pasta inexistente."), 404)
    }
  }
  static func read(_ path: String, at: Int64, count: Int) throws -> Data {
    if path == "Exemplos/100 GiB.bin" { return Data(repeating: 0, count: count) }
    let data = path == "Leia-me.txt" ? hello : pdf
    return data.subdata(in: Int(at)..<Int(at) + count)
  }
}

extension Remote {
  // Some compatible services ignore If-None-Match on CopyObject. Publish
  // with the conditional completion used by the multipart writer instead.
  @discardableResult func copyS3(
    _ source: String, _ dest: String, entry: Entry, from origin: Remote? = nil,
    reviewed: (digest: Data, session: Storage.ReadSession, directories: BatchDirectories)? = nil,
    relocating: S3Relocation? = nil, moving: S3MoveRecovery? = nil,
    finderTrash: (body: FinderDelivery, session: Storage.ReadSession)? = nil,
    check: () throws -> Void
  ) throws -> Entry {
    let input = origin ?? self
    guard input === self || input.p.canCopyOnService(to: p) else {
      throw Failure(L("Conexões S3 incompatíveis."))
    }
    guard p.kind == .s3, entry.versioned, !entry.directory, entry.size >= 0 else {
      throw Failure(L("Operação indisponível."))
    }
    if let reviewed {
      guard input === self, p.batchNameOperation == .duplicateS3, reviewed.digest.count == 32,
        parent(source).utf8.elementsEqual(reviewed.directories.source.utf8),
        parent(dest).utf8.elementsEqual(reviewed.directories.destination.utf8),
        source.remoteName?.utf8.elementsEqual(entry.name.utf8) == true,
        reviewed.session.owner.profile.id == p.id
      else { throw BatchNameFolder.unavailable }
      try reviewed.session.check()
    }
    if moving != nil && (reviewed != nil || relocating == nil) { throw S3MoveRecovery.unconfirmed }
    if let relocating {
      guard input === self, relocating.matches(source, entry: entry, destination: dest) else {
        throw S3MoveRecovery.unconfirmed
      }
    }
    // For a protected Finder move, do the source half of the comparison
    // before creating a new object. A server can reuse an ETag. Compare
    // the actual Finder ranges as well as the full body, then require the
    // pinned revision and the exact bytes of the new copy before removal.
    if let finderTrash {
      guard let relocating, reviewed == nil, moving == nil,
        S3Trash.original(dest)?.utf8.elementsEqual(source.utf8) == true,
        finderTrash.body.digest.count == 32
      else { throw S3Trash.unavailable }
      try check()
      guard
        try publicationDigest(
          source, entry: entry, verifying: finderTrash.body.ranges, reading: finderTrash.session,
          check: check) == finderTrash.body.digest
      else { throw FinderVersions.changed }
      try check()
      try relocating.confirmSource(on: self)
    }
    let metadata = try relocating?.original.attributes ?? input.s3Metadata(
      input.p.url(source), matching: entry.etag, reading: reviewed?.session)
    try check()
    let tag: String
    if entry.size == 0 {
      let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try Data().write(to: empty, options: .withoutOverwriting)
      defer { try? FileManager.default.removeItem(at: empty) }
      #if DEBUG
        try beforePublish?(dest)
      #endif
      try input.confirmMetadata(
        metadata, url: input.p.url(source), etag: entry.etag, reading: reviewed?.session)
      try check()
      try call(p.url(dest), headers: ["If-None-Match: *"] + metadata.writeHeaders, upload: empty)
      guard let handle else { throw Failure(L("Sessão indisponível.")) }
      tag = String(cString: channel_etag(handle))
    } else {
      tag = try multipart(
        p.url(dest), source: .object(source, entry, input, reviewed?.session), length: entry.size,
        condition: "If-None-Match: *", path: dest, metadata: metadata,
        headers: metadata.writeHeaders, previous: nil, check: check)
    }
    // Capture the ID before a listing or HEAD replaces the response headers.
    if let relocating {
      guard let handle else { throw S3MoveRecovery.unconfirmed }
      try relocating.recordPublication(handle)
    }
    // The conditional write has returned. All calls below are reads,
    // including the listing and the final metadata checks.
    let previous = readSession
    if let session = reviewed?.session ?? moving?.session { readSession = session }
    defer { readSession = previous }
    func lookup(_ remote: Remote, _ path: String) throws -> Entry? {
      guard let name = path.remoteName else { return nil }
      return try remote.list(parent(path)).first { $0.name.utf8.elementsEqual(name.utf8) }
    }
    try check()
    guard !tag.isEmpty, let copy = try lookup(self, dest), !copy.directory, copy.versioned,
      copy.etag.utf8.elementsEqual(tag.utf8), copy.size == entry.size
    else { throw Failure(L("Cópia não confirmada.")) }
    if let reviewed {
      // Comparing two current copies alone cannot prove approval.
      guard try batchS3Digest(source, entry, check: check) == reviewed.digest,
        try batchS3Digest(dest, copy, check: check) == reviewed.digest
      else { throw BatchNameFolder.changed }
    } else if let moving {
      let original = try moveDigest(source, entry: entry, retaining: moving.output, check: check)
      guard original == moving.output.written,
        try moveDigest(dest, entry: copy, check: check) == original
      else { throw S3MoveRecovery.unconfirmed }
      try requireMovePath(dest, entry: copy, source: source, original: entry, check: check)
    } else {
      let original =
        try finderTrash?.body.digest ?? input.digest(source, entry: entry, check: check)
      guard try digest(dest, entry: copy, check: check) == original,
        try lookup(self, dest) == copy, try lookup(input, source) == entry
      else { throw Failure(L("Cópia não confirmada.")) }
    }
    if let relocating {
      try relocating.confirmCopy(copy, on: self)
      try relocating.confirmSource(on: self)
    } else {
      try confirmMetadata(metadata, url: p.url(dest), etag: copy.etag)
      try input.confirmMetadata(metadata, url: input.p.url(source), etag: entry.etag)
    }
    try check()
    if let reviewed {
      // Another client can introduce an ambiguous parent even while the
      // exact object keys, their metadata and both digests still match.
      let pair = BatchNameFolder.Pair(from: entry, to: copy.name)
      let latest = try reviewed.directories.read(check: check) { try list($0) }
      guard BatchNameRecord.Copies(pair, listings: latest, operation: .duplicateS3)?.duplicate == copy else {
        throw BatchNameFolder.changed
      }
    }
    return copy
  }

  private enum MultipartSource {
    case file(URL, UploadSnapshot)
    case object(String, Entry, Remote, Storage.ReadSession?)
  }

  @discardableResult private func multipart(
    _ dest: String, source: MultipartSource, length: Int64, condition: String, path: String,
    metadata: S3Metadata?, headers: [String], previous: Entry?,
    journalFiles: JournalFiles? = nil, check: () throws -> Void
  ) throws -> String {
    let minimum: Int64
    switch source {
    case .file: minimum = 8 << 20
    case .object: minimum = 512 << 20
    }
    let chunk = max(minimum, (length - 1) / 10000 + 1)
    guard chunk <= 5 << 30 else { throw Failure(L("Arquivo inválido.")) }
    let key = try p.path(path)
    let initData = try call(
      dest + "?uploads=", method: "POST", headers: ["Content-Length: 0"] + headers
    )
    // Only use a verified ID for the first part or for automatic cleanup.
    let upload = try MultipartListing.initiated(initData, bucket: p.bucket, key: key)
    let query = "uploadId=" + escape(upload)
    var published = false
    var lease: ExclusiveLease?
    defer {
      if !published { _ = try? call(dest + "?" + query, method: "DELETE") }
      lease?.finish()
    }
    if case .file(let file, _) = source {
      lease = try MultipartRecord.attach(
        p, path: path, file: file, upload: upload)
      if lease != nil { try journalFiles?.remember("multipart.plist") }
    }
    var xml = "<CompleteMultipartUpload>"
    var offset: Int64 = 0
    var number = 1
    while offset < length {
      try check()
      let size = min(chunk, length - offset)
      let part = dest + "?partNumber=" + String(number) + "&" + query
      let tag: String
      switch source {
      case .file(let file, let snapshot):
        try call(part, upload: file, snapshot: snapshot, partOffset: offset, partSize: size)
        guard let handle else { throw Failure(L("Sessão indisponível.")) }
        tag = try MultipartListing.tag(String(cString: channel_etag(handle)))
        #if DEBUG
          if number == 1 { onWriteStage?("firstPart") }
        #endif
      case .object(let original, let entry, let input, _):
        let key = try (input.p.bucket + "/" + input.p.path(original)).remoteParts
          .map(escape).joined(separator: "/")
        var headers = [
          "Content-Length: 0", "x-amz-copy-source: /" + key,
          "x-amz-copy-source-if-match: " + entry.etag,
        ]
        if size < length {
          headers.append("x-amz-copy-source-range: bytes=\(offset)-\(offset+size-1)")
        }
        let data = try call(part, method: "PUT", headers: headers)
        tag = try MultipartListing.copied(data)
      }
      xml += "<Part><PartNumber>\(number)</PartNumber><ETag>\(tag)</ETag></Part>"
      offset += size
      number += 1
    }
    xml += "</CompleteMultipartUpload>"
    let manifest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data(xml.utf8).write(to: manifest, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: manifest) }
    #if DEBUG
      try beforePublish?(path)
    #endif
    try check()
    if let metadata {
      switch source {
      case .file: try confirmMetadata(metadata, url: dest, etag: previous?.etag)
      case .object(let original, let entry, let input, let reading):
        try input.confirmMetadata(
          metadata, url: input.p.url(original), etag: entry.etag, reading: reading)
      }
    }
    try check()
    let result = try call(
      dest + "?" + query, method: "POST", headers: [condition, "Content-Type: application/xml"],
      upload: manifest)
    guard
      let tag = try? MultipartListing.completed(
        result, bucket: p.bucket, key: key, upload: upload)
    else { throw Failure(L("Publicação não confirmada."), 502) }
    published = true
    return tag
  }
}

extension Provider {
  // Preserve a handshake reset eligible for one read-only retry. TLS
  // policy or trust failures must never trigger a retry in plain FTP.
  func ftpsFailure(_ code: Int32) -> Failure? {
    guard protectedFTP else { return nil }
    let reason: String
    switch code {
    case 35:
      reason = L(
        "Não foi possível iniciar o TLS. Confira a porta e o modo FTPS, explícito ou implícito.")
    case 60:
      reason = L(
        "Não foi possível confirmar o certificado do servidor FTPS. Confira o nome do servidor e a validade do certificado."
      )
    case 64:
      reason = L(
        "O servidor recusou a proteção exigida pelo FTPS. Confirme se o TLS está ativo nos canais de controle e de dados."
      )
    case 67:
      reason = L("O servidor FTPS recusou o acesso. Confira a conta e a permissão de acesso.")
    default: return nil
    }
    return Failure(reason, 502)
  }
}
