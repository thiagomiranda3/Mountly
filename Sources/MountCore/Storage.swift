import CryptoKit
import Foundation
import Synchronization

/// Remote handles and cache mutations belong to the volume queue. A
/// read-only browser may take an immutable, unexpired directory snapshot.
package final class Storage: @unchecked Sendable {
  package let profile: Profile
  // Menu and detail views can redraw frequently. Determine eligibility once
  // for this immutable mount, then verify the live account at each decision.
  package let cloudCopyService: CloudCopySource.Service?
  package func matchesCloudCopy(_ current: Account) -> Bool {
    guard let service = cloudCopyService, profile == current.profile,
      profile.root.utf8.elementsEqual(current.profile.root.utf8),
      let owner = try? remote.account.copyIdentity(for: service),
      let candidate = try? current.copyIdentity(for: service)
    else { return false }
    return owner == candidate && owner.sameAccount(as: candidate)
      && owner.address.utf8.elementsEqual(candidate.address.utf8)
  }

  package let fileHistory: FileHistory
  private let queue = DispatchQueue(label: "Mountly.volume", qos: .userInitiated)
  private let health: TransportHealth
  private let foreground = ReadAdmission()
  private let auxiliary: AuxiliaryRead?
  let billingStart = Mutex<(Date, VolumeHealth)?>(nil)
  package var transportHealth: VolumeHealth { health.snapshot }
  package var memoryPressure: Bool {
    memory.capacity(instanceID, budget: readPolicy.budget).pressure
  }
  package var activeReservations: Int { MutationGuard.shared.count(for: profile) }
  private let remote: Remote
  private let bulk = BulkReader()
  var bulkAvailable: Bool { bulk.available }
  private let versionTraffic = Mutex(RangeTraffic())
  let readWaiters = ReadWaiters()
  var diskIsReading: Bool { versionTraffic.withLock { $0.needsQueue() } }
  let networkReads = DiskReads()
  private struct RangeQueue: Sendable {
    weak var value: DiskReads?
  }
  private let rangeQueues = Mutex<[RangeQueue]>([])
  // Attach on first use, including for an image decoded from an offline
  // manifest. A listing-only browser never has any range queues to notify.
  func observeRanges(_ queue: DiskReads) {
    rangeQueues.withLock { queues in
      queues.removeAll { $0.value == nil }
      if !queues.contains(where: { $0.value === queue }) {
        queues.append(RangeQueue(value: queue))
      }
    }
  }
  package let readActivity = ReadActivity()
  private let idle: DispatchSourceTimer?
  private weak var activeCatalog: LargeCatalog?
  private var catalogDates = [String: ContinuousClock.Instant]()
  private var currentDirectory: CatalogRecheck?
  private var confirmedCatalogFiles = [String: ContinuousClock.Instant]()
  // Preserve exact seconds for a bounded number of confirmed SFTP files,
  // including after an idle disconnect. Clear only on a new catalog.
  private var catalogSeconds = [SHA256.Digest: Int64]()
  private let folders = DirectoryCache()
  private let instanceID = UUID()
  private let memory: ReadMemory
  var imageTransfers: ImageTransfers { memory.transfers }
  private var memoryHits = 0, diskHits = 0
  private var ahead = ReadAhead()
  private var recent = RecentRanges()
  private let cache: BlockCache
  private let idleSeconds: Int
  private let readPolicy: ReadPolicy
  private let rcloneReads: Bool
  private let power: PowerEvents?
  private var reducedPower: Bool { power?.limited == true }
  // Coalescing covers actual readers, not speculative bytes. On a custom
  // budget, never grow a batch beyond that limit or split a required read.
  var readBatchLimit: Int { batchLimit(power: reducedPower) }
  func batchLimit(power: Bool) -> Int {
    let base = profile.bandwidth == 0 ? 8 << 20 : 1 << 20
    let custom = (profile.volumeMemory ?? .automatic) != .automatic
    let ceiling = custom ? min(base, readPolicy.budget) : base
    return memory.permitsParallelRead && !power ? ceiling : min(ceiling, 1 << 20)
  }
  // DiskImages sends adjacent 2 MiB reads on distinct connections. Dividing
  // each in half interleaves their first halves and creates artificial holes.
  // Preserve the system's demand when resource limits allow it.
  var imageReadLimit: Int {
    // One rclone process can serve the entire interval. Its unversioned
    // entries bypass the SSD even when another volume uses that cache.
    // Never join an in-flight read or speculate on an unversioned entry.
    guard readPolicy.adaptive, profile.readOnly,
      rcloneReads || ((profile.kind.web || profile.kind == .sftp) && !cache.enabled)
    else {
      return 1 << 20
    }
    return min(2 << 20, max(1 << 20, readBatchLimit))
  }
  private let pressure: DispatchSourceMemoryPressure?
  package convenience init(
    _ account: Account, idleSeconds: Int = 30, blockKiB: Int = 512, cache: BlockCache = .shared
  ) throws {
    try self.init(account, idleSeconds: idleSeconds, blockKiB: blockKiB, cache: cache,
                  memory: .shared, observePressure: true)
  }
  init(
    _ account: Account, idleSeconds: Int = 30, blockKiB: Int = 512, cache: BlockCache = .shared,
    memory: ReadMemory, observePressure: Bool = false
  ) throws {
    try account.profile.validate()
    guard !account.profile.kind.native else { throw Failure(L("Use a montagem nativa do macOS.")) }
    // Dispatch sources must be activated before release. A throwing
    // profile validation must not leave an inactive source to deallocate.
    pressure = observePressure ? DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical]) : nil
    idle = DispatchSource.makeTimerSource(queue: queue)
    auxiliary = nil
    health = TransportHealth()
    self.profile = account.profile
    cloudCopyService = account.cloudCopyService
    rcloneReads = account.profile.kind.cloud && !account.usesDropboxAPI
    self.fileHistory = FileHistory(account.profile)
    self.memory = memory
    self.cache = cache
    self.remote = Remote(account, health: health)
    self.idleSeconds = max(1, idleSeconds)
    readPolicy = ReadPolicy(account.profile, blockKiB: blockKiB)
    power = account.profile.saveBattery == true ? PowerEvents.observe() : nil
    idle?.setEventHandler { [weak self] in
      self?.clear(idle: true)
      self?.readActivity.retire(unlessNewerThan: .now - .seconds(4))
      self?.remote.disconnect()
    }
    idle?.activate()
    pressure?.setEventHandler { [weak self] in self?.refresh() }
    pressure?.resume()
  }
  // A concurrent reader owns a separate transport and a private listing
  // cache. No idle timer, pressure source, file history or power observer is
  // created. The volume's normal idle policy never touches a live writer.
  private init?(reading source: Storage) {
    guard let permit = AuxiliaryRead(source.profile) else { return nil }
    auxiliary = permit
    profile = source.profile
    cloudCopyService = source.cloudCopyService
    fileHistory = source.fileHistory
    memory = source.memory
    cache = source.cache
    readPolicy = source.readPolicy
    rcloneReads = source.rcloneReads
    power = source.power
    health = source.health
    remote = Remote(source.remote.account, health: source.health)
    idleSeconds = 0
    idle = nil
    pressure = nil
  }

  /// Set only for the duration of a synchronous read. Store the owner
  /// and generation inline, including for hits that never need the network.
  struct ReadSession: Sendable {
    let owner: Storage
    let generation: UInt64
    var control: DownloadControl? = nil
    func check() throws {
      try control?.checkCancelled()
      try owner.checkReadSession(generation)
    }
  }

  /// Bind a read to the original volume even if an upload lends it an
  /// auxiliary connection. Never carry the check into a later mutation.
  private func readTurn<T>(
    _ session: UInt64, on lane: Storage, control: DownloadControl? = nil,
    _ operation: (Storage) throws -> T
  ) -> Result<T, Error> {
    // Check the generation again in the caller *before* unwrapping the
    // result. A late 404 must not establish absence in a new session.
    Result {
      try checkReadSession(session)
      try control?.checkCancelled()
      let previous = lane.remote.readSession
      lane.remote.readSession = ReadSession(owner: self, generation: session, control: control)
      defer { lane.remote.readSession = previous }
      return try operation(lane)
    }
  }

  private func readOnly<T: Sendable>(
    session: UInt64? = nil, _ operation: @escaping @Sendable (Storage) throws -> T
  ) async throws -> T {
    try await runRead("", browsing: false, session: session, operation)
  }

  /// A dispatch queue cannot see the cancellation of its Swift caller.
  /// Bind one signal to each physical read. A cloud directory query can
  /// also block in a subprocess or wait for a response before any bytes.
  private func runRead<T: Sendable>(
    _ path: String, browsing: Bool, directoryInfo: Bool = false, session expected: UInt64? = nil,
    interruptible: Bool = false, display: ((UploadReads) -> T?)? = nil,
    cachedDisplay: ((DirectoryCache.Listing) throws -> T)? = nil,
    _ operation: @escaping @Sendable (Storage) throws -> T
  ) async throws -> T {
    let session = expected ?? sessionGeneration
    func admit(_ stop: DownloadControl?) async throws -> T {
      try await admittedRead(
        path, browsing: browsing, directoryInfo: directoryInfo, session: session,
        stop: stop, display: display, cachedDisplay: cachedDisplay, operation)
    }
    guard interruptible || profile.kind.cloud else { return try await admit(nil) }
    let stop = DownloadControl()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await admit(stop)
    } onCancel: { stop.cancel() }
  }

  private func admittedRead<T: Sendable>(
    _ path: String, browsing: Bool, directoryInfo: Bool, session: UInt64,
    stop: DownloadControl?, display: ((UploadReads) -> T?)?,
    cachedDisplay: ((DirectoryCache.Listing) throws -> T)?,
    _ operation: @escaping @Sendable (Storage) throws -> T
  ) async throws -> T {
    let attempt: ReadAdmission.Outcome<Result<T, Error>> = try await run(ifBusy: .reconsider) {
      store in
      .value(store.readTurn(session, on: store, control: stop, operation))
    }
    if case .value(let result) = attempt {
      try checkReadSession(session)
      return try result.get()
    }
    // The regular lookup also answers missing names from a valid, full
    // listing. Finder probes for optional sidecars even when listing a
    // directory. Do not make those lookups wait behind a blocked GET.
    if browsing, let cachedDisplay, profile.readOnly, !profile.usesLargeCatalog,
      let listing = folders.recent(
        directoryInfo ? parent(path) : path, ttl: listingTTL, concurrent: true)
    {
      try Task.checkCancellation()
      let result = Result { try cachedDisplay(listing) }
      try checkReadSession(session)
      return try result.get()
    }
    while true {
      try Task.checkCancellation()
      let position = foreground.position
      try checkReadSession(session)
      let window = browsing ? position.upload : nil
      if let window {
        try checkReadSession(window.session)
        if let saved = display?(window) {
          try checkReadSession(session)
          return saved
        }
      }
      let lane =
        window.flatMap { auxiliaryReader($0, path: path, directoryInfo: directoryInfo) } ?? self
      let turn = try await foreground.submit(
        on: lane.queue, during: position, redirectable: browsing
      ) { [self] in
        if lane === self {
          defer { scheduleIdle() }
          return readTurn(session, on: self, control: stop, operation)
        }
        return countAuxiliary(lane.remote) { readTurn(session, on: lane, control: stop, operation) }
      }
      if case .value(let result) = turn {
        try checkReadSession(session)
        return try result.get()
      }
    }
  }

  private func auxiliaryReader(
    _ window: UploadReads, path: String, directoryInfo: Bool
  ) -> Storage? {
    guard profile.bandwidth == 0, memory.permitsParallelRead,
      readPolicy.allowsParallel(power: reducedPower),
      window.allows(path, directoryInfo: directoryInfo)
    else { return nil }
    return window.connection(create: { Storage(reading: self) })
  }

  private func scheduleIdle() {
    idle?.schedule(deadline: .now() + Double(idleSeconds), repeating: .never)
  }

  private func run<T: Sendable>(
    ifBusy fallback: T? = nil, _ operation: @escaping @Sendable (Storage) throws -> T
  ) async throws -> T {
    try await foreground.execute(on: queue, ifBusy: fallback) { [self] in
      defer { scheduleIdle() }
      return try operation(self)
    }
  }
  #if DEBUG
    @TaskLocal static var readEnqueued: (@Sendable () -> Void)?
    func observeDirectoryPages(_ hook: @escaping @Sendable (Data, [Entry]?, Bool) -> Void)
      async throws
    {
      try await run { $0.remote.onDirectoryPage = hook }
    }
    func observeWriteStages(_ hook: @escaping @Sendable (String) -> Void) async throws {
      try await run { $0.remote.onWriteStage = hook }
    }
    func interceptFTPCommand(_ hook: @escaping @Sendable (String) throws -> Void) async throws {
      try await run { $0.remote.beforeFTPCommand = hook }
    }
    func interceptPublication(_ hook: @escaping @Sendable (String) throws -> Void) async throws {
      try await run { $0.remote.beforePublish = hook }
    }
  #endif
  deinit { memory.remove(instanceID) }

  func nativeRootProbeAbsent(_ name: String) -> Bool {
    folders.rootProbeAbsent(name, ttl: listingTTL)
  }
  private func clear(
    scheduled: Bool = false, idle: Bool = false, preserveRootProbes: Bool = false
  ) {
    folders.removeAll(scheduled: scheduled, idle: idle, preserveRootProbes: preserveRootProbes)
    catalogDates.removeAll()
    confirmedCatalogFiles.removeAll()
    currentDirectory = nil
    recent = RecentRanges()
    memory.remove(instanceID)
    ahead = ReadAhead()
  }
  func endSequence() {
    foreground.position.upload?.currentReader?.endSequence()
    queue.async { self.ahead = ReadAhead() }
  }
  package func refresh() {
    refresh(preserveRootProbes: false)
  }

  // A batch in a child folder never targets an item in the root. Drop
  // all listings and positive data as usual. Native metadata lookups
  // can reuse a known absence until the original expiry.
  func refreshAfterBatch(in folder: String) {
    refresh(preserveRootProbes: !folder.isEmpty)
  }

  private func refresh(preserveRootProbes: Bool) {
    foreground.position.upload?.currentReader?.refresh(preserveRootProbes: preserveRootProbes)
    folders.willClear()
    queue.async { self.clear(scheduled: true, preserveRootProbes: preserveRootProbes) }
  }
  /// Bypass independently cached blocks for a verified DAV download.
  /// The same validator is sometimes attached to two different contents.
  func directDAVRead(
    _ path: String, entry: Entry, range: Range<Int64>, browsing: Bool, session: UInt64
  ) async throws -> Data {
    try await runRead(path, browsing: browsing, session: session, interruptible: true) { lane in
      let resolved = try lane.canonical(path)
      guard try lane.lookup(resolved) == entry else { throw Failure(L("Destino modificado."), 412) }
      return try lane.remote.read(resolved, entry: entry, at: range.lowerBound, count: range.count)
    }
  }

  #if DEBUG
    var waitingDAVReaders: Int { bulk.waitingCount }
  #endif

  /// Reserve one fresh response. The client cannot substitute cached
  /// ranges or share bytes with a concurrent download.
  func independentStream(
    _ path: String, entry: Entry, range: Range<Int64>, browsing: Bool,
    session: UInt64, control: DownloadControl?, serverFile: OfflineServerCopy? = nil
  ) async throws -> StreamTicket {
    let cloudRead = profile.kind.cloudNetworkReader && !profile.usesLocalDisk
      && browsing && control == nil && serverFile == nil
    guard profile.kind.web || profile.kind.usesRename || cloudRead else {
      throw FolderComparison.changed
    }
    while true {
      try Task.checkCancellation()
      try control?.checkReading()
      try checkReadSession(session)
      if let ticket = try await openStream(
        path, entry: entry, range: range, session: session, independent: true,
        managedCopy: control != nil, browsing: browsing, serverFile: serverFile)
      {
        return ticket
      }
      try await bulk.waitIfBusy(control: control) { try self.checkReadSession(session) }
    }
  }

  func openStream(
    _ path: String, entry: Entry, range: Range<Int64>, session: UInt64,
    companion: CompanionStream? = nil, independent: Bool = false, managedCopy: Bool = false,
    browsing: Bool = false, serverFile: OfflineServerCopy? = nil
  ) async throws
    -> StreamTicket?
  {
    guard
      profile.kind.cloud || profile.kind.usesRename
        || (profile.kind.web
          && (independent || companion != nil || !entry.versioned || !cache.enabled))
    else { return nil }
    return try await runRead(path, browsing: browsing, session: session) { [self] s in
      let resolved: String
      if let serverFile {
        // The export just re-listed each exact ancestor. A
        // second lookup here could resolve an older Finder spelling or
        // version. Only a private, unshared export can use this source.
        try serverFile.validate(self)
        try Self.requireComparisonFile(path, entry: entry)
        guard independent, managedCopy, !browsing, companion == nil,
          serverFile.path.utf8.elementsEqual(path.utf8), serverFile.entry == entry
        else { throw OfflineServerCopy.changed }
        resolved = path
      } else {
        resolved = try s.canonical(path)
        guard let current = try s.lookup(resolved), current == entry else {
          throw Failure(L("Destino modificado."), 412)
        }
      }
      try checkReadSession(session)
      let cloud = try s.profile.kind.cloud ? s.remote.cloud() : nil
      let canGrow =
        (managedCopy || companion != nil) && range.count >= 8 << 20 && s.profile.bandwidth == 0
        && s.readPolicy.allowsParallel(power: s.reducedPower)
      let allowance =
        canGrow
        ? CopyAllowance(
          memory: memory, owner: instanceID, budget: readPolicy.budget,
          paired: companion != nil)
        : nil
      // Register the stream on the real volume, atomically with the
      // generation check. A reset must see and retire every old stream.
      return try generation.withLock { current in
        guard current == session else { throw Self.readSessionChanged }
        return bulk.start(
          account: s.remote.account, path: resolved, entry: entry, range: range, cloud: cloud,
          // Verification and a recovering reader require their own response.
          // No owner key means no subscription in either direction.
          health: health, owner: independent ? nil : instanceID, generation: session,
          companion: companion, allowance: allowance)
      }
    }
  }
  func stopReading() {
    bulk.stop()
    readActivity.retire()
  }
  // The volume queue may be blocked in a transport call when the Mac sleeps.
  // Invalidate in the caller, without waiting for that call or closing its handle.
  private let generation = Mutex<UInt64>(0)
  package var sessionGeneration: UInt64 { generation.withLock { $0 } }

  // A reply can finish after disconnect (new generation) or ejection
  // (meter retired, same generation). Capture both before suspending.
  struct ReadStamp: Sendable {
    let generation: UInt64
    let epoch: UInt64
  }
  var readStamp: ReadStamp {
    generation.withLock { ReadStamp(generation: $0, epoch: readActivity.epoch) }
  }

  /// A decision made in a dialog belongs to both the mount and the
  /// connection on which it was made. Remounts can reuse generation zero.
  package struct Session: Sendable, Equatable {
    fileprivate let owner: UUID
    let generation: UInt64
  }
  package var currentSession: Session {
    Session(owner: instanceID, generation: sessionGeneration)
  }
  package func checkSession(_ approved: Session) throws {
    guard approved == currentSession else {
      throw Failure(L("A sessão mudou. Confira os dados antes de confirmar novamente."), 502)
    }
  }
  func checkSession(_ token: UInt64) throws {
    guard token == sessionGeneration else {
      throw Failure(L("A sessão mudou. Confira o servidor antes de retomar o envio."), 502)
    }
  }
  static var readSessionChanged: Failure {
    Failure(L("A sessão mudou. Reinicie a leitura para conferir a versão do arquivo."), 502)
  }
  package func checkReadSession(_ token: UInt64) throws {
    guard token == sessionGeneration else { throw Self.readSessionChanged }
  }
  package func resetSession() {
    // Queue the eviction before any reader can observe the new generation.
    let listeners = generation.withLock {
      $0 &+= 1
      bulk.stop()
      folders.willClear()
      queue.async {
        self.clear(scheduled: true)
        self.remote.disconnect()
        self.idle?.schedule(deadline: .distantFuture)
      }
      // Delayed cleanup may run after the first read of the next session.
      return readActivity.reset()
    }
    for listener in listeners { listener.yield(()) }
    readWaiters.wake()
    foreground.sessionChanged()
    let queues = rangeQueues.withLock { $0.compactMap(\.value) }
    if !queues.isEmpty {
      Task(executorPreference: Bridge.requests) {
        for queue in queues { await queue.sessionChanged(self) }
      }
    }
  }

  // A snapshot is observational. It never starts a session or extends its life.
  package struct Statistics: Sendable {
    package let requests: Int, bytes: Int64, connected: Bool, streaming: Bool
    package let cachedBytes: Int, peakBytes: Int, budgetBytes: Int, ssdBytes: Int
    package let volumeBytes: Int, volumeLimit: Int, readAheadLimit: Int
    package let powerSaving: Bool, memoryPressure: Bool
    package let memoryHits: Int, diskHits: Int, listingHits: Int, entries: Int
  }
  private func statisticsOnQueue() -> Statistics {
    let totals = bulk.totals
    let directories = folders.totals
    let extra = versionTraffic.withLock { $0 }
    let pool = memory.snapshot
    let local = memory.capacity(instanceID, budget: readPolicy.budget)
    let limited = reducedPower
    return Statistics(
      requests: remote.requests + totals.0 + extra.requests,
      bytes: remote.readBytes + totals.1 + extra.bytes,
      connected: remote.handle != nil || totals.2 || extra.active > 0,
      streaming: totals.2 || extra.active > 0,
      cachedBytes: pool.bytes, peakBytes: pool.peak, budgetBytes: pool.limit,
      ssdBytes: cache.byteCount,
      volumeBytes: local.bytes, volumeLimit: local.limit,
      readAheadLimit: readPolicy.ceiling(
        power: limited, pressure: local.pressure, room: local.room),
      powerSaving: limited, memoryPressure: local.pressure,
      memoryHits: memoryHits, diskHits: diskHits, listingHits: directories.hits,
      entries: directories.entries)
  }

  package func statistics() async -> Statistics {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: self.statisticsOnQueue()) }
    }
  }

  /// The panel can already show completed transport calls when the volume
  /// queue is blocked. Wait once for a full snapshot without opening another
  /// connection, polling or extending the idle timer.
  @concurrent package func displayStatistics(
    whileBusy preview: @Sendable (VolumeHealth) async -> Void
  ) async throws -> Statistics {
    let first: ReadAdmission.Outcome<Statistics> = try await foreground.execute(
      on: queue, ifBusy: .reconsider
    ) { .value(self.statisticsOnQueue()) }
    try Task.checkCancellation()
    if case .value(let sample) = first { return sample }
    await preview(transportHealth)
    while true {
      let result = try await foreground.submit(on: queue, during: foreground.position) {
        self.statisticsOnQueue()
      }
      try Task.checkCancellation()
      if case .value(let sample) = result { return sample }
    }
  }
  func transferred() async throws -> Int64 { await statistics().bytes }
  package func metrics() async throws -> (Int, Bool) {
    let values = await statistics()
    return (values.requests, values.connected)
  }
  // Darwin may return decomposed names. Resolve each component to the bytes supplied by the server.
  private func canonical(_ path: String, reviewing: Bool = false) throws -> String {
    if let activeCatalog {
      guard !reviewing else { throw FolderComparison.changed }
      return try activeCatalog.resolve(path).path
    }
    var result = ""
    for name in try pathParts(path) {
      let (entries, index) = try listCanonical(result)
      if reviewing { try Self.requireUnambiguous(name, in: entries) }
      result = result.appendingRemote(
        index[name].map { entries[$0].name } ?? name.precomposedStringWithCanonicalMapping)
    }
    return result
  }
  private static func requireUnambiguous(_ name: String, in entries: [Entry]) throws {
    // Every reviewed component must still be unambiguous on a case-insensitive Mac.
    let folded = TransferPreview.folded(name)
    guard !entries.contains(where: {
      !$0.name.utf8.elementsEqual(name.utf8) && TransferPreview.folded($0.name) == folded
    }) else { throw FolderComparison.changed }
  }
  private func listing(_ path: String) throws -> (
    entries: [Entry], index: [String: Int], directory: String
  ) {
    if let hit = folders.recent(path, ttl: listingTTL) {
      return (hit.entries, hit.index, hit.directory)
    }
    let directory = try canonical(path)
    let (entries, index) = try listCanonical(directory)
    return (entries, index, directory)
  }
  private var listingTTL: Duration { .seconds(profile.ttl > 0 ? profile.ttl : 15) }
  private func cached(_ path: String) -> ([Entry], [String: Int])? {
    guard let cached = folders.recent(path, ttl: listingTTL) else { return nil }
    return (cached.entries, cached.index)
  }
  private func listCanonical(
    _ path: String, imageBudget: Int? = nil, fresh: Bool = false
  ) throws -> ([Entry], [String: Int]) {
    if !fresh, let hit = cached(path) { return hit }
    var values = try remote.list(path, imageBudget: imageBudget)
    if values.count > FolderPages.limit {
      values.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    }
    return (values, folders.insert(values, for: path))
  }
  private func cachedEntry(_ path: String) -> Entry? {
    guard let leaf = path.remoteName, let listing = folders[parent(path)],
      let position = listing.index[leaf]
    else { return nil }
    return listing.entries[position]
  }

  private func lookup(_ path: String) throws -> Entry? {
    if path.isEmpty { return .root }
    if let activeCatalog {
      let value = try activeCatalog.resolve(path)
      if profile.kind != .s3 {
        return try lookupInCatalog(value.path, entry: value.entry)
      }
      // The mounted tree is a snapshot, not proof that an object is still current.
      if value.entry.directory {
        _ = try remote.bucketPage(value.path, token: "", limit: 1, requirePrefix: true)
      } else {
        try remote.confirmCatalogObject(value.path, entry: value.entry)
      }
      return value.entry
    }
    let (values, index, _) = try listing(parent(path))
    guard let name = path.remoteName, let i = index[name] else {
      return nil
    }
    return values[i]
  }

  func checkConnection(session: UInt64? = nil) async throws -> ConnectionResult {
    switch profile.kind {
    case .s3:
      return try await readOnly(session: session) { try $0.remote.checkS3Connection() }
    case .sftp:
      return try await readOnly(session: session) { try $0.remote.checkSSHConnection() }
    case .dav:
      return try await readOnly(session: session) { try $0.remote.checkDAVConnection() }
    default:
      _ = try await list("", session: session)
      return .available
    }
  }

  /// Do not put exploratory pages in the authoritative directory cache.
  /// In particular, a partial page can never establish that an object is absent.
  package func browse(_ path: String, cursor: String = "", session: UInt64? = nil) async throws
    -> BrowsePage
  {
    guard !profile.canWrite, try pathParts(path).joined(separator: "/") == path else {
      throw Failure(L("Operação indisponível."), 405)
    }
    return try await readOnly(session: session) { s in
      let limit = 60
      if s.profile.kind == .s3 {
        let (entries, next) = try s.remote.bucketPage(path, token: cursor, limit: limit)
        guard next.isEmpty || next != cursor, next.utf8.count <= 8192, entries.count <= limit else {
          throw Failure(L("Listagem incompleta ou ambígua."))
        }
        return BrowsePage(
          items: try Listing.checked(entries, in: path), next: next.isEmpty ? nil : next)
      }
      let offset = cursor.isEmpty ? 0 : Int(cursor) ?? -1
      let all = try s.listing(path).entries
      guard (0...all.count).contains(offset) else { throw Failure(L("Listagem incompleta.")) }
      let items = Array(all.dropFirst(offset).prefix(limit))
      let end = offset + items.count
      return BrowsePage(items: items, next: end < all.count ? String(end) : nil)
    }
  }

  package func incompleteUploads(after cursor: UploadCursor? = nil, filter: String = "")
    async throws -> IncompletePage
  {
    try await readOnly { try $0.remote.incomplete(cursor, filter: filter) }
  }
  func batchUploads(_ path: String, after cursor: UploadCursor?, session: Session)
    async throws -> IncompletePage
  {
    try checkSession(session)
    return try await runRead("", browsing: false, session: session.generation, interruptible: true) {
      try $0.remote.incomplete(cursor, filter: path)
    }
  }

  func batchParts(_ item: IncompleteUpload, session: Session) async throws -> S3BatchUploads.Total {
    try checkSession(session)
    return try await runRead("", browsing: false, session: session.generation, interruptible: true) {
      lane in
      let parts = try lane.remote.parts(item) {
        try self.checkSession(session)
        try lane.remote.readSession?.check()
      }
      return S3BatchUploads.Total(count: parts.count, bytes: parts.reduce(0) { $0 + $1.bytes })
    }
  }

  package func reviewUpload(_ item: IncompleteUpload, base: URL = Journal.root) async throws
    -> UploadReview
  {
    let session = currentSession
    return try await readOnly(session: session.generation) { lane in
      // A spare read connection may do the work. The review always
      // belongs to the volume on which the user opened it.
      try lane.remote.reviewParts(
        item, journals: Journal.pending(lane.profile.id, base: base), session: session
      ) {
        try self.checkReadSession(session.generation)
      }
    }
  }
  package func abortReviewed(_ review: UploadReview) async throws {
    try checkSession(review.session)
    try Task.checkCancellation()
    try await run { store in
      try store.checkSession(review.session)
      try store.remote.abortReviewed(review) { try store.checkSession(review.session) }
    }
  }
  package func restore(_ info: S3ObjectInfo, days: Int, tier: RestoreTier) async throws {
    try checkSession(info.session)
    try Task.checkCancellation()
    try await run { store in
      try store.checkSession(info.session)
      try store.remote.restore(info, days: days, tier: tier) {
        try store.checkSession(info.session)
      }
    }
  }
  // The configured root of a profile is a virtual directory even if all
  // its objects were deleted. A reviewed batch must not recreate it.
  func validateS3Base(_ path: String, session: UInt64) async throws {
    guard profile.kind == .s3 else { throw FolderComparison.changed }
    try checkSession(session)
    if try !profile.path(path).isEmpty {
      try await run { store in
        try store.checkSession(session)
        _ = try store.remote.bucketPage(path, token: "", limit: 1, requirePrefix: true, flat: true)
      }
      try checkSession(session)
    }
  }

  // Resolve every prefix and fetch its children in the same queue turn.
  // The batch invalidates the listing cache once before these checks.
  func reviewedChildren(_ folder: String, session: UInt64) async throws -> [Entry] {
    try await run { store in
      try store.checkSession(session)
      guard store.profile.kind == .s3,
        try store.canonical(folder).utf8.elementsEqual(folder.utf8),
        try store.lookup(folder)?.directory == true
      else { throw FolderComparison.changed }
      let entries = try store.listCanonical(folder).0
      try store.checkSession(session)
      return entries
    }
  }

  private static func markerProof(_ path: String, on remote: Remote) throws -> Data {
    guard remote.p.kind == .s3, !path.isEmpty else { throw FolderCopy.conflict(path) }
    try remote.call(remote.p.url(path, directory: true), method: "HEAD")
    guard let handle = remote.handle else { throw S3Metadata.unavailable }
    let fields = try S3Metadata.response(handle, expected: nil, inspectOnly: true)
    guard let tag = fields["etag"], Entry(name: path, etag: tag).versioned,
      fields["content-length"] == "0"
    else { throw FolderCopy.conflict(path) }
    let stamp = [
      "Mountly S3 marker", path, tag, fields["last-modified"] ?? "",
      fields["x-amz-version-id"] ?? "",
    ]
    return Data(SHA256.hash(data: Data(stamp.joined(separator: "\0").utf8)))
  }

  // A directory in ListObjects can be an implicit CommonPrefix created
  // by an unrelated object. Confirm the exact, zero-length marker via HEAD.
  func markerProof(_ path: String, session: UInt64) async throws -> Data {
    let result = try await run { storage in
      try storage.checkSession(session)
      return try Self.markerProof(path, on: storage.remote)
    }
    try checkSession(session)
    return result
  }

  package func storageClass(_ path: String, entry: Entry) async throws -> String {
    try await objectInfo(path, entry: entry).storageClass
  }
  package func objectInfo(_ path: String, entry: Entry) async throws -> S3ObjectInfo {
    let session = currentSession
    return try await readOnly(session: session.generation) {
      try $0.remote.objectInfo(path, entry: entry, session: session)
    }
  }
  package func history(_ path: String, after: S3Cursor? = nil, limit: Int = 40) async throws
    -> S3History
  {
    try await readOnly { try $0.remote.history(path, after: after, limit: limit) }
  }
  func recordPairedReadFallback() { health.recordPairedReadFallback() }

  func reserveParallelRead() -> Bool {
    readPolicy.allowsParallel(power: reducedPower)
      && memory.reservePair(instanceID, budget: readPolicy.budget)
  }
  func releaseParallelRead() { memory.releasePair(instanceID) }

  /// Runs on the auxiliary queue. A discarded work item made no request.
  func countAuxiliary<T>(_ transport: Remote, showingActivity: Bool = false, _ operation: () -> T)
    -> T
  {
    if showingActivity { versionTraffic.withLock { $0.active += 1 } }
    let requests = transport.requests
    let bytes = transport.readBytes
    defer {
      versionTraffic.withLock {
        if showingActivity { $0.active -= 1 }
        $0.requests += transport.requests - requests
        $0.bytes += transport.readBytes - bytes
      }
    }
    return operation()
  }

  func acquireVersionLane() async throws -> VersionLane? {
    try await run { s in VersionLane(account: s.remote.account, health: s.health) }
  }

  func extraRange(
    _ read: VersionRead, offset: Int64, count: Int = VersionWindow.block, lane: VersionLane
  ) async throws -> Data {
    guard read.session.owner === self else { throw Self.readSessionChanged }
    return try await read.perform {
      versionTraffic.withLock { $0.active += 1 }
      defer { versionTraffic.withLock { $0.active -= 1 } }
      return try await lane.read(read, offset: offset, count: count)
    }
  }

  func versionData(_ read: VersionRead, offset: Int64, count: Int) async throws -> Data {
    guard read.session.owner === self else { throw Self.readSessionChanged }
    return try await read.perform {
      try await readOnly(session: read.session.generation) {
        try read.read(from: $0.remote, offset: offset, count: count)
      }
    }
  }
  var catalogReserve: Int64 { cache.reservedSpace }
  func useCatalog(_ catalog: LargeCatalog) async throws {
    try await run { storage in
      try storage.checkReadSession(catalog.generation)
      storage.clear()
      storage.catalogSeconds.removeAll()
      for folder in catalog.folders { storage.catalogDates[folder.path] = folder.listedAt }
      storage.activeCatalog = catalog
    }
  }
  func catalogBody(_ path: String, generation: UInt64) async throws -> CatalogBody {
    let cancelled = Mutex(false)
    return try await withTaskCancellationHandler {
      try await run { storage in
        let response = try storage.remote.catalogBody(path, keepFree: storage.catalogReserve) {
          if cancelled.withLock({ $0 }) { throw CancellationError() }
          try storage.checkReadSession(generation)
        }
        try storage.checkReadSession(generation)
        return response
      }
    } onCancel: {
      cancelled.withLock { $0 = true }
    }
  }

  /// When the initial listing expires, validate a single known file if
  /// supported. A success applies only to that path, for at most one TTL.
  /// When a directory is needed, replace all its earlier point confirmations.
  private func lookupInCatalog(_ path: String, entry: Entry) throws -> Entry? {
    let folder = parent(path)
    if let date = catalogDates[folder], date.duration(to: .now) < listingTTL { return entry }
    catalogDates[folder] = nil
    let token = sessionGeneration
    let key = profile.kind == .sftp ? SHA256.hash(data: Data(path.utf8)) : nil
    let previous = key.flatMap { catalogSeconds[$0] }
    let directory: CatalogRecheck
    if previous == nil, let currentDirectory, currentDirectory.path == folder,
      currentDirectory.date.duration(to: .now) < listingTTL
    {
      directory = currentDirectory
    } else {
      self.currentDirectory = nil
      if !entry.directory, let activeCatalog, try activeCatalog.folder(folder).count > 4096 {
        if let stamp = confirmedCatalogFiles[path], stamp.duration(to: .now) < listingTTL {
          return entry
        }
        confirmedCatalogFiles[path] = nil
        do {
          let seconds = try remote.confirmCatalogFile(path, expected: entry)
          try checkReadSession(token)
          if let previous, seconds != previous { throw CatalogItem.changed }
          if let key, let seconds, previous == nil {
            if catalogSeconds.count >= 256, let old = catalogSeconds.keys.first {
              catalogSeconds[old] = nil
            }
            catalogSeconds[key] = seconds
          }
          if confirmedCatalogFiles.count >= 256 {
            confirmedCatalogFiles.removeAll(keepingCapacity: true)
          }
          confirmedCatalogFiles[path] = .now
          return entry
        } catch CatalogItem.unsupported {
          try checkReadSession(token)
          // Once a precise time has been observed, a new minute-level
          // listing cannot supersede it, even if the name and size match.
          if previous != nil { throw CatalogItem.changed }
        }
      }
      confirmedCatalogFiles.removeAll()
      let check = { [self] in try checkReadSession(token) }
      let body = try remote.catalogBody(folder, keepFree: catalogReserve, check: check)
      directory = try CatalogRecheck(body, path: folder, keepFree: catalogReserve, check: check)
      try check()
      currentDirectory = directory
    }
    let fresh = try directory.find(entry.name)
    try checkReadSession(token)
    guard let fresh else { return nil }
    guard
      fresh.directory
        ? entry.directory && fresh.name.utf8.elementsEqual(entry.name.utf8)
        : fresh == entry
    else { throw Failure(L("Arquivo modificado. Remonte o disco local."), 412) }
    return fresh
  }

  /// A single non-authoritative page. Changes to the session invalidate the
  /// entire build, including a change during the final request.
  func catalogPage(_ folder: String, cursor: String, count: Int, generation: UInt64)
    async throws -> ([Entry], String)
  {
    guard profile.usesLargeCatalog, profile.kind == .s3, (1...1000).contains(count) else {
      throw Failure(L("Operação indisponível."), 405)
    }
    return try await run { storage in
      try storage.checkReadSession(generation)
      let page = try storage.remote.bucketPage(folder, token: cursor, limit: count)
      try storage.checkReadSession(generation)
      guard page.0.count <= count, page.1.utf8.count <= 8192 else {
        throw Failure(L("Listagem incompleta ou ambígua."))
      }
      return page
    }
  }
  // Only directory queries opt in. Leave the serial queue before
  // retrying so the Swift task can observe cancellation and a waiting
  // writer can run. Never re-enter a write or verification operation.
  private func directoryRead<T: Sendable>(
    _ path: String, browsing: Bool = false, directoryInfo: Bool = false,
    session expected: UInt64? = nil, copyControl: DownloadControl? = nil,
    display: ((UploadReads) -> T?)? = nil,
    cachedDisplay: ((DirectoryCache.Listing) throws -> T)? = nil,
    _ operation: @escaping @Sendable (Storage) throws -> T
  ) async throws -> T {
    let session = expected ?? sessionGeneration
    func query() async throws -> T {
      if let copyControl {
        // A manifest requires an ordered read, never the display-only
        // view of a folder that an upload is still changing.
        return try await DownloadControl.interruptibleRead(copyControl) { [self] in
          try await runRead(path, browsing: false, session: session, interruptible: true, operation)
        }
      }
      return try await runRead(
        path, browsing: browsing, directoryInfo: directoryInfo, session: session,
        display: display, cachedDisplay: cachedDisplay, operation)
    }
    return try await retryDirectoryRead(session: session, query)
  }

  /// Both normal and dedicated readers must discard a truncated FTP
  /// response. The retry starts a new read, never a write transaction.
  private func retryDirectoryRead<T: Sendable>(
    session: UInt64, _ query: () async throws -> T
  ) async throws -> T {
    do {
      return try await query()
    } catch let error as Failure where error.interruption == .incompleteFTPList {
      try Task.checkCancellation()
      try checkReadSession(session)
      return try await query()
    }
  }

  /// Only for traversal from the root through names returned by the server.
  /// Their exact spelling is already known, even after a parent cache eviction.
  func imageEntries(_ path: String, remaining: Int, session: UInt64? = nil) async throws -> [Entry]
  {
    guard remaining >= 0 else {
      throw Compatibility.failure(L("Limite de 200.000 itens no disco."), at: path)
    }
    return try await directoryRead(path, session: session) { storage in
      let entries = try storage.listCanonical(path, imageBudget: remaining).0
      guard entries.count <= remaining else {
        throw Compatibility.failure(L("Limite de 200.000 itens no disco."), at: path)
      }
      return entries
    }
  }

  package func checkDAVLock(_ path: String, entry: Entry) async throws -> DAVLockState {
    let session = sessionGeneration
    guard profile.kind == .dav,
      try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8)
    else { throw Failure(L("Operação indisponível."), 405) }
    return try await directoryRead(path, browsing: true, directoryInfo: true, session: session) {
      storage in
      try storage.remote.davLock(path, matching: entry)
    }
  }

  /// A single review can reuse a connection across listings and small
  /// files. It owns no idle timer. Large reads still share the bounded
  /// streaming lane. Retire the reader with the explicit review.
  struct OfflineReader: Sendable {
    let owner: Storage
    let session: UInt64
    let lane: Storage?
    private let control = DownloadControl()

    private func read<T: Sendable>(
      _ operation: @escaping @Sendable (Remote) throws -> T
    ) async throws -> T {
      try Task.checkCancellation()
      try owner.checkReadSession(session)
      let target = lane ?? owner
      return try await withTaskCancellationHandler {
        let value: Result<T, Error> = try await target.run { transport in
          let work = {
            owner.readTurn(session, on: transport, control: control) {
              try control.checkCancelled()
              return try operation($0.remote)
            }
          }
          if transport === owner { return work() }
          return owner.countAuxiliary(transport.remote, showingActivity: true, work)
        }
        try Task.checkCancellation()
        try owner.checkReadSession(session)
        return try value.get()
      } onCancel: {
        control.cancel()
      }
    }

    /// A live listing for a parent returned by the server. Do not read
    /// from or publish to the Finder directory cache.
    func list(_ path: String) async throws -> [Entry] {
      try await owner.retryDirectoryRead(session: session) {
        try await read { try $0.list(path, imageBudget: 200_000) }
      }
    }

    // Every page is a separate queue turn. The directory cache must
    // neither supply nor receive this private verification inventory.
    func vaultPage(_ root: String, token: String, limit: Int) async throws -> ([Entry], String) {
      try await read { try $0.vaultPage(root, token: token, limit: limit) }
    }

    func vaultSiblings() async throws -> [Entry] {
      try await read { try $0.list("") }
    }

    func vaultMarker(_ path: String) async throws -> Data {
      try await read { try Storage.markerProof(path, on: $0) }
    }

    func stage(_ item: OfflinePreload.Item, in folder: URL, confirm: Bool = false)
      async throws -> OfflinePreload.Staged
    {
      guard lane != nil, owner.profile.kind.web, owner.permitsOfflineCheck else {
        throw CancellationError()
      }
      return try await read { remote in
        func check() throws {
          try control.checkCancelled()
          guard owner.permitsOfflineCheck else { throw CancellationError() }
        }
        let staged = try OfflinePreload.stage(item, in: folder) { handle in
          try remote.streamDigest(
            item.path, entry: item.entry, retaining: DigestCopy(handle), check: check)
        }
        if confirm {
          let second = try remote.streamDigest(
            item.path, entry: item.entry, retaining: nil, check: check)
          guard second == staged.digest else { throw CopyNode.changed }
        }
        return staged
      }
    }

    func digest(
      _ path: String, entry: Entry, retaining output: CopyStage.Writer? = nil,
      observe: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Data {
      // If another operation owns the endpoint's auxiliary connection,
      // queue the payload on the existing bulk reader. Never allocate a
      // third background connection or hold the folder queue for a GET.
      let stream = entry.size > 0 && lane == nil && owner.offlineParallelismAllowed
      if entry.size > 4 << 20 || stream {
        return try await owner.comparisonDigest(
          path, entry: entry, session: session, streamOnly: stream, retaining: output,
          observe: observe)
      }
      try Storage.requireComparisonFile(path, entry: entry)
      let data = try await read { remote in
        try remote.read(path, entry: entry, at: 0, count: Int(entry.size))
      }
      // Never wait for the local destination on the volume's directory queue.
      try Task.checkCancellation()
      guard data.count == entry.size else { throw FolderComparison.changed }
      try output?.append(data)
      return Data(SHA256.hash(data: data))
    }
  }

  private var offlineParallelismAllowed: Bool {
    profile.bandwidth == 0 && memory.permitsParallelRead
      && readPolicy.allowsParallel(power: reducedPower)
      && (profile.kind.usesRename || profile.kind.web)
  }

  var permitsOfflineCheck: Bool {
    offlineParallelismAllowed && !ProcessInfo.processInfo.isLowPowerModeEnabled
  }

  func offlineReader(session: UInt64) -> OfflineReader {
    OfflineReader(
      owner: self, session: session,
      lane: offlineParallelismAllowed ? Storage(reading: self) : nil)
  }

  package func list(
    _ path: String, session: UInt64? = nil, copyControl: DownloadControl? = nil
  ) async throws -> [Entry] {
    try await directoryRead(path, session: session, copyControl: copyControl) {
      try $0.listing(path).entries
    }
  }

  /// This listing is display-only. Synchronization, deletion proofs and
  /// publication must still go through their own serialized preflight.
  private func finderSnapshot(_ path: String, browsing: Bool) async throws -> (
    directory: String, entries: [Entry]
  ) {
    try await directoryRead(
      path, browsing: browsing,
      display: { window in
        guard let entries = window.listing(path) else { return nil }
        return (window.directory, entries)
      }, cachedDisplay: { ($0.directory, $0.entries) }
    ) { store in
      let items = try store.listing(path)
      return (items.directory, items.entries)
    }
  }

  func finderList(_ path: String) async throws -> [Entry] {
    try await finderSnapshot(path, browsing: true).entries
  }

  /// Only the directory spelling paired with this response can identify
  /// our empty reservations. Finder can request the decomposed equivalent.
  func finderDirectory(
    _ path: String, pages: FolderPages, browsing: Bool = true
  ) async throws -> FinderDirectory {
    let snapshot = try await finderSnapshot(path, browsing: browsing)
    try Task.checkCancellation()
    return pages.visible(snapshot.entries, in: snapshot.directory)
  }
  // FSKit asks for one directory buffer at a time. Compute the directory
  // verifier once per listing instead of hashing every name on every page.
  package func snapshot(_ path: String) async throws -> ([Entry], UInt64) {
    try await directoryRead(path) { volume in
      let values = try volume.listing(path).entries
      if let verifier = volume.folders[path]?.verifier { return (values, verifier) }
      var hash = Hasher()
      for entry in values {
        hash.combine(entry.name)
        hash.combine(entry.directory)
      }
      let version = UInt64(bitPattern: Int64(hash.finalize())) | 1
      volume.folders.setVerifier(version, for: path)
      return (values, version)
    }
  }
  func finderPages(reservations: FinderReservations?) -> FolderPages {
    FolderPages(reservations: reservations, cache: folders)
  }
  func visiblePath(_ path: String, pages: FolderPages) async throws -> String {
    let session = sessionGeneration
    var visible = ""
    var real = ""
    for name in try pathParts(path) {
      // Resolve synthetic pages against the same directory Finder sees.
      // A temporary or claim must not shift an item into another page.
      let folder = real
      let (items, i): ([Entry], Int) = try await directoryRead(
        folder, browsing: true, session: session,
        display: { window in
          guard let items = window.listing(folder),
            let position = items.firstIndex(where: { $0.name == name })
          else { return nil }
          return (items, position)
        },
        cachedDisplay: { listing in
          guard let i = listing.index[name] else { throw Failure(L("Item não encontrado."), 404) }
          return (listing.entries, i)
        }
      ) { store in
        let (items, index) = try store.listCanonical(folder)
        guard let i = index[name] else { throw Failure(L("Item não encontrado."), 404) }
        return (items, i)
      }
      try checkReadSession(session)
      let item = items[i]
      // Reveal must agree with search even without synthetic pages. Keep
      // ordinary small-folder lookups on their existing indexed path.
      if items.count > FolderPages.limit || FinderReservations.candidate(item) {
        let shown = pages.visible(items, in: folder)
        guard let position = shown.position(of: i) else {
          throw Failure(L("Item não encontrado."), 404)
        }
        if shown.count > FolderPages.limit {
          let first = position - position % FolderPages.size
          visible = visible.appendingRemote(pages.name(first, shown.count))
        }
      }
      real = real.appendingRemote(item.name)
      visible = visible.appendingRemote(item.name)
    }
    return visible
  }
  // Resolve Darwin's spelling and the corresponding entry on the same
  // volume queue turn. A subsequent operation must match both exactly.
  private func resolveForRead(_ path: String, fresh: Bool) throws -> (String, Entry?) {
    if fresh { clear() }
    let resolved = try canonical(path)
    return (resolved, try lookup(resolved))
  }

  func resolvedItem(_ path: String, fresh: Bool = false, session: UInt64? = nil) async throws -> (
    String, Entry?
  ) {
    try await readOnly(session: session) { try $0.resolveForRead(path, fresh: fresh) }
  }

  /// A cached absence can predate a second Mac's create. Refresh just
  /// the parent before accepting a zero-byte WebDAVFS reservation. The
  /// actual publication still checks for a race under the writer lease.
  func finderCreationPath(_ path: String, session: UInt64) async throws -> String {
    try await readOnly(session: session) { store in
      guard store.activeCatalog == nil, let name = path.remoteName else {
        throw Failure(L("Somente leitura."), 403)
      }
      let folder = try store.canonical(parent(path))
      let (_, index) = try store.listCanonical(folder, fresh: true)
      guard index[name] == nil else { throw Failure(L("Destino modificado."), 412) }
      return folder.appendingRemote(name.precomposedStringWithCanonicalMapping)
    }
  }

  /// Private metadata requests need the same cancellation signal as a
  /// payload, even while waiting on the serial volume queue. The fresh
  /// lookup and its pause sequence are one observation.
  func resolveForCopy(
    _ path: String, fresh: Bool, session: UInt64, control: DownloadControl,
    during required: UInt64? = nil
  ) async throws -> (path: String, entry: Entry?, sequence: UInt64) {
    let initial = control.pauseSequence
    let result = try await control.review(during: required) { sequence in
      try checkReadSession(session)
      let reload = fresh || sequence != initial
      return try await DownloadControl.interruptibleRead(control) { [self] in
        try await runRead("", browsing: false, session: session, interruptible: true) {
          try $0.resolveForRead(path, fresh: reload)
        }
      }
    }
    try checkReadSession(session)
    return (result.value.0, result.value.1, result.sequence)
  }

  func resolvedFile(_ path: String, fresh: Bool = false, session: UInt64? = nil) async throws -> (
    path: String, entry: Entry
  ) {
    let (remote, value) = try await resolvedItem(path, fresh: fresh, session: session)
    guard let entry = value, !entry.directory else {
      throw Failure(L("Item não encontrado."), 404)
    }
    return (remote, entry)
  }
  package func filePath(_ path: String) async throws -> String {
    try await resolvedFile(path).path
  }
  // A cached listing can predate a second Mac's edit. Confirm a known
  // file directly when possible. A point reply never refreshes the TTL
  // for siblings or authorizes a write. Keep auxiliary reads available.
  func conditionalEntry(_ path: String, session: UInt64) async throws -> Entry {
    try await conditionalRead(path, session: session).entry
  }

  func conditionalRead(_ path: String, session: UInt64) async throws
    -> (entry: Entry, revision: S3ReadRevision?)
  {
    try await runRead(path, browsing: true, directoryInfo: true, session: session) { store in
      if path.isEmpty { return (.root, nil) }
      let missing = Failure(L("Item não encontrado."), 404)
      if store.activeCatalog != nil {
        guard let entry = try store.lookup(path) else { throw missing }
        return (entry, nil)
      }
      let parent = try store.canonical(path.remoteParent)
      guard let name = path.remoteName else { throw missing }
      if store.profile.kind.web, let (items, byName) = store.cached(parent),
        let i = byName[name], !items[i].directory
      {
        let known = items[i]
        let exact = parent.appendingRemote(known.name)
        switch store.profile.kind {
        case .s3:
          let reply = try store.remote.confirmsS3Read(exact, entry: known)
          if reply.confirmed { return (known, reply.revision) }
        case .dav:
          if try store.remote.davFileIfSupported(exact) == known { return (known, nil) }
        default: break
        }
      }
      let (entries, index) = try store.listCanonical(parent, fresh: true)
      guard let position = index[name] else { throw missing }
      return (entries[position], nil)
    }
  }

  package func stat(
    _ path: String, browsing: Bool = false, session: UInt64? = nil,
    copyControl: DownloadControl? = nil
  ) async throws -> Entry
  {
    try Task.checkCancellation()
    if browsing && path.isEmpty { return .root }
    return try await directoryRead(
      path, browsing: browsing, directoryInfo: true, session: session, copyControl: copyControl,
      display: { $0.info(path) },
      cachedDisplay: { listing in
        guard let leaf = path.remoteName, let i = listing.index[leaf] else {
          throw Failure(L("Item não encontrado."), 404)
        }
        return listing.entries[i]
      }
    ) { store in
      guard let e = try store.lookup(path) else { throw Failure(L("Item não encontrado."), 404) }
      return e
    }
  }
  package func read(
    _ path: String, entry: Entry, at: Int64, count: Int, checkVersion: Bool = false,
    browsing: Bool = false, session: UInt64? = nil
  ) async throws -> Data
  {
    try await readRange(
      path, entry: entry, at: at, count: count, checkVersion: checkVersion, image: false,
      browsing: browsing, session: session)
  }
  func readMounted(
    _ path: String, entry: Entry, at: Int64, count: Int, image: Bool, session: UInt64? = nil
  )
    async throws -> Data
  {
    let track = profile.kind == .s3
    if track { versionTraffic.withLock { $0.beginRead() } }
    defer { if track { versionTraffic.withLock { $0.endRead() } } }
    return try await readRange(
      path, entry: entry, at: at, count: count, checkVersion: true, image: image, browsing: true,
      session: session)
  }
  private func readRange(
    _ path: String, entry: Entry, at: Int64, count: Int, checkVersion: Bool, image: Bool,
    browsing: Bool, session: UInt64?
  ) async throws -> Data {
    guard at >= 0, count >= 0, count <= 16 << 20, !entry.directory else {
      throw Failure(L("Intervalo inválido."), 416)
    }
    if at >= entry.size || count == 0 { return Data() }
    defer { if Task.isCancelled { endSequence() } }
    let n = min(count, Int(entry.size - at))
    let token = session ?? sessionGeneration
    let bytes: Data = try await runRead(path, browsing: browsing, session: token, interruptible: true) { s in
      // A read-only exFAT image already contains S3's exact key bytes.
      // Its conditional GET validates the ETag, range and object size.
      // Do not re-list an entire directory just to resolve a thumbnail.
      // Require a new GET on expiry even if a hot block is still in RAM.
      // Large catalog lookups cannot refresh a multi-million item folder.
      // Pin the object's version with the same conditional GET as a disk
      // without a persistent cache. A cache hit must not waive that check.
      let cacheTicket = s.cache.ticket
      let ssd = cacheTicket != nil && !(image && s.profile.usesLargeCatalog)
      let pinned =
        image && s.profile.usesLocalDisk && s.profile.readOnly
        && s.profile.kind == .s3 && entry.versioned && !ssd
      if pinned {
        let parts = try pathParts(path)
        guard parts.last?.utf8.elementsEqual(entry.name.utf8) == true,
          parts.joined(separator: "/").utf8.elementsEqual(path.utf8)
        else { throw Failure(L("Caminho inválido."), 400) }
        if let (items, index) = s.cached(parent(path)) {
          guard let i = index[entry.name], items[i] == entry
          else { throw Failure(L("Arquivo modificado. Remonte o disco local."), 412) }
        }
      } else if checkVersion, try s.lookup(path) != entry {
        throw Failure(L("Arquivo modificado. Remonte o disco local."), 412)
      }
      let reusable = entry.versioned || s.profile.kind == .demo
      var prediction = s.ahead
      s.ahead = ReadAhead()
      let space = s.memory.capacity(s.instanceID, budget: s.readPolicy.budget)
      let ceiling = s.readPolicy.ceiling(
        power: s.reducedPower, pressure: space.pressure, room: space.room)
      // A full DiskImages burst already carries the contiguous demand.
      // Prefetching past a partial batch could cross a hole or repeat
      // another reader's bytes when the remaining connections arrive.
      let demandOnly = image && n >= 2 << 20 && s.readPolicy.adaptive
      let planned =
        reusable && !demandOnly
        ? prediction.observe(
          path: path, entry: entry, at: at, count: n,
          ceiling: ceiling, adaptive: s.readPolicy.adaptive) : n
      var prefix = Data()
      if reusable,
        let cached = s.memory.get(
          s.instanceID, path: path, entry: entry, at: at, count: n,
          allowPrefix: !ssd && entry.versioned, since: pinned ? .now - s.listingTTL : nil)
      {
        s.memoryHits += 1
        if cached.count == n {
          prediction.delivered()
          s.ahead = prediction
          return cached
        }
        prefix = cached
      }
      // With persistent caching, RecentRanges already splices overlapping
      // hits using whole, individually verified blocks. Leave its keys intact.
      let missingAt = at + Int64(prefix.count)
      let missing = n - prefix.count
      let length = planned - prefix.count
      let canonical = try pinned ? path : s.canonical(path)
      let cacheKey =
        prefix.isEmpty && ssd
        ? BlockCache.key(profile: s.profile, path: canonical, entry: entry, at: at, count: length)
        : nil
      let data: Data
      if let cacheKey {
        s.recent.select(canonical, entry: entry)
        func lookupBlock(_ key: String, _ size: Int) -> Data? {
          let start = ContinuousClock.now
          guard let hit = s.cache.get(key, count: size, ticket: cacheTicket) else { return nil }
          s.health.recordCacheHit(start.duration(to: .now))
          return hit
        }
        if let hit = lookupBlock(cacheKey, length) {
          s.recent.record(at..<(at + Int64(length)))
          s.diskHits += 1
          data = hit
        } else {
          func key(_ span: Range<Int64>) -> String? {
            if span.lowerBound == at && span.count == length { return cacheKey }
            return BlockCache.key(
              profile: s.profile, path: canonical, entry: entry, at: span.lowerBound,
              count: span.count)
          }
          let result = try s.recent.read(
            at: at, count: n, planned: length, lookupBudget: space.room
          ) { span in
            key(span).flatMap { lookupBlock($0, span.count) }
          } fetch: { span in
            let bytes = try s.remote.read(
              canonical, entry: entry, at: span.lowerBound, count: span.count)
            if let slot = key(span) { s.cache.put(bytes, for: slot, ticket: cacheTicket) }
            return bytes
          }
          if result.reused { s.diskHits += 1 }
          data = result.data
        }
      } else {
        data = try s.remote.read(canonical, entry: entry, at: missingAt, count: length)
      }
      guard data.count >= missing else { throw Failure(L("Leitura incompleta."), 502) }
      if reusable {
        prediction.delivered()
        s.ahead = prediction
      }
      if reusable && length <= ceiling
        && (!s.readPolicy.adaptive || length <= 512 << 10 || length > missing)
      {
        s.memory.put(
          s.instanceID, path: path, entry: entry, at: missingAt, bytes: data,
          budget: s.readPolicy.budget, requested: missing)
      }
      if prefix.isEmpty { return data.prefix(n) }
      prefix.append(data.prefix(missing))
      return prefix
    }
    try Task.checkCancellation()
    try checkReadSession(token)
    return bytes
  }
  func verifyUpload(_ path: String, entry: Entry, session: UInt64? = nil) async throws
    -> SHA256.Digest
  {
    try await readback(path, entry: entry, exactPath: false, session: session ?? sessionGeneration)
  }

  // A replay must match the full stream on this volume's provider.
  func requireFinderContent(_ file: FinderLocks.File, matching delivered: FinderDelivery)
    async throws
  {
    let path = file.path
    let entry = file.entry
    let token = file.session
    try checkReadSession(token)
    try Self.requireComparisonFile(path, entry: entry)
    let digest: Data
    if entry.size == 0 && profile.kind.web && entry.versioned {
      guard delivered.ranges.isEmpty else { throw FinderVersions.documentChanged }
      digest = try await runRead(path, browsing: false, session: token, interruptible: true) { s in
        try s.remote.digestEmptyWebFile(path, entry: entry) { try s.checkSession(token) }
      }
    } else {
      digest = try await Data(
        readback(path, entry: entry, exactPath: true, session: token,
                 streamOnly: entry.size > 4 << 20, verifying: delivered.ranges))
    }
    try checkReadSession(token)
    guard digest == delivered.digest else { throw FinderVersions.documentChanged }
  }

  // The caller has checked the raw path against a complete listing.
  // Never resolve another spelling while fetching a comparison range.
  func comparisonDigest(
    _ path: String, entry: Entry, session: UInt64, streamOnly: Bool = false,
    retaining output: CopyStage.Writer? = nil, observe: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> Data {
    try checkReadSession(session)
    try Self.requireComparisonFile(path, entry: entry)
    return try await Data(
      readback(
        path, entry: entry, exactPath: true, session: session,
        streamOnly: streamOnly, retaining: output, observe: observe))
  }

  private static func requireComparisonFile(_ path: String, entry: Entry) throws {
    let parts = try pathParts(path)
    guard !entry.directory, entry.size >= 0,
      parts.last?.utf8.elementsEqual(entry.name.utf8) == true,
      parts.joined(separator: "/").utf8.elementsEqual(path.utf8)
    else { throw FolderComparison.changed }
  }

  private func readback(
    _ path: String, entry: Entry, exactPath: Bool, session token: UInt64,
    streamOnly: Bool = false, progress: UploadReporter? = nil,
    retaining output: CopyStage.Writer? = nil, observe: (@Sendable (Int64) -> Void)? = nil,
    verifying ranges: [DigestTransfer.RangeProof] = []
  ) async throws
    -> SHA256.Digest
  {
    var hash = SHA256()
    var verifier = DigestTransfer.RangeVerifier(expected: entry.size, proofs: ranges)
    let weak = !entry.versioned && entry.size >= 2 << 20 && profile.kind != .demo
    var fresh: StreamTicket?
    var last: ContinuousClock.Instant? = observe == nil ? nil : .now
    func advanced(_ bytes: Int64) {
      progress?.reading(bytes, of: entry.size)
      if let previous = last, bytes != entry.size,
        previous.duration(to: .now) >= .milliseconds(180)
      {
        last = .now
        observe?(bytes)
      }
    }
    progress?.reading(0, of: entry.size)
    if streamOnly || (entry.versioned && entry.size > 4 << 20 && profile.kind.web)
      || (weak && exactPath)
    {
      // A DAV ETag may identify two different byte sequences. If Finder
      // owns the connection, wait outside the volume queue. Two ranges
      // could attest to a file that never existed on the server.
      repeat {
        try Task.checkCancellation()
        if exactPath {
          fresh = try await run { store in
            try store.checkReadSession(token)
            let cloud = try store.profile.kind.cloud ? store.remote.cloud() : nil
            return try store.generation.withLock { current in
              guard current == token else { throw Self.readSessionChanged }
              return store.bulk.start(
                account: store.remote.account, path: path, entry: entry, range: 0..<entry.size,
                cloud: cloud, health: store.health, generation: token)
            }
          }
        } else {
          fresh = try await openStream(
            path, entry: entry, range: 0..<entry.size, session: token, independent: true)
        }
        if fresh != nil || (!streamOnly && (profile.kind != .dav || weak)) { break }
        try await bulk.waitIfBusy(control: nil) { try self.checkReadSession(token) }
      } while true
    }
    if (weak && !exactPath) || fresh != nil {
      var received: Int64 = 0
      try await consume(
        path, entry: entry, range: 0..<entry.size, prepared: fresh, allowCachedFallback: false,
        session: token
      ) { chunk in
        try checkSession(token)
        try output?.append(chunk)
        verifier?.append(chunk, at: received)
        hash.update(data: chunk)
        received += Int64(chunk.count)
        advanced(received)
      }
      try checkSession(token)
      guard received == entry.size else { throw Failure(L("Leitura incompleta."), 502) }
      try verifier?.requireComplete()
      return hash.finalize()
    }
    // If the streaming lane is busy a weak object must fit one response.
    // Never splice ranges which have no shared strong validator.
    if weak && entry.size > 16 << 20 { throw Failure(L("Leitura incompleta."), 503) }
    var offset: Int64 = 0
    while offset < entry.size {
      let start = offset
      let n = min(weak ? 16 << 20 : 4 << 20, Int(entry.size - offset))
      // Release the volume queue after each chunk. Finder reads and
      // cancellation can then run during a long verification.
      let data = try await run { s in
        try s.checkSession(token)
        let key = try exactPath ? path : s.canonical(path)
        return try s.remote.read(key, entry: entry, at: start, count: n)
      }
      guard data.count == n else { throw Failure(L("Leitura incompleta.")) }
      try Task.checkCancellation()
      try output?.append(data)
      verifier?.append(data, at: offset)
      hash.update(data: data)
      offset += Int64(n)
      advanced(offset)
    }
    try checkSession(token)
    try verifier?.requireComplete()
    return hash.finalize()
  }
  package enum Change: Sendable {
    case put(URL, Entry?)
    case mkdir, delete
    case move(String)
    case copyS3(String, Entry)
    case recycleS3(String, S3ObjectInfo, delivered: FinderDelivery? = nil)
    case trashDAV(String, Entry, restoring: Bool, delivered: FinderDelivery? = nil)
  }
  /// DispatchQueue work cannot see cancellation of the calling Swift task.
  /// Check through preflight, including after acquiring a temporary claim.
  /// A cancellation must not suppress cleanup of an acquired claim.
  private func runMutation(
    session: UInt64,
    _ operation: @escaping @Sendable (Storage, () throws -> Void) throws -> String
  ) async throws -> String {
    let cancelled = Mutex(false)
    return try await withTaskCancellationHandler {
      try await run { storage in
        try operation(storage) {
          if cancelled.withLock({ $0 }) { throw CancellationError() }
          try storage.checkSession(session)
        }
      }
    } onCancel: {
      cancelled.withLock { $0 = true }
    }
  }

  // A path for a new file can legitimately have missing components.
  // A successful publication needs positive proof of every directory.
  private func publishedEntry(
    _ path: String, session: UInt64, beforeRead: Bool = false,
    reviewing: Bool = false, vault: S3VaultWriteScope? = nil
  ) async throws
    -> Entry
  {
    try await run { storage in
      try storage.checkSession(session)
      storage.clear()
      if let vault {
        guard reviewing, storage.profile.acceptsS3Vault, storage.activeCatalog == nil else {
          throw FolderComparison.changed
        }
        let fresh = try vault.checked(
          using: storage.remote, siblings: storage.listCanonical("").0, adding: path
        ) { try storage.checkSession(session) }
        guard let file = fresh.entries[path], !file.directory else {
          throw FolderComparison.changed
        }
        return file
      }
      let changed = Failure(L("O destino mudou durante o envio."), 412)
      guard storage.activeCatalog == nil else { throw changed }
      let parts = try pathParts(path)
      guard let name = parts.last else { throw changed }
      func require(_ component: String, in folder: String) throws -> Entry {
        try storage.checkSession(session)
        let (entries, index) = try storage.listCanonical(folder)
        if reviewing { try Self.requireUnambiguous(component, in: entries) }
        guard let position = index[component],
          entries[position].name.utf8.elementsEqual(component.utf8)
        else { throw changed }
        return entries[position]
      }

      // Listing.s3 checks the full key in the original parent, with the
      // usual delimiter and permissions. Before GET only that key and its
      // validator matter. Final confirmation must walk every page again.
      if beforeRead && !reviewing && storage.profile.kind == .s3 {
        let candidate = try storage.remote.readbackCandidate(path)
        try storage.checkSession(session)
        return candidate
      }
      var folder = ""
      for part in parts.dropLast() {
        guard try require(part, in: folder).directory else { throw changed }
        folder = folder.appendingRemote(part)
      }
      let entry = try require(name, in: folder)
      guard !entry.directory else { throw changed }
      try storage.checkSession(session)
      return entry
    }
  }

  /// Only repeat the read-only name lookup. This runs before writing a
  /// reservation, temporary file, or other command with side effects.
  private func initialPath(_ path: String, upload: Bool, check: () throws -> Void) throws -> String
  {
    do {
      return try canonical(path)
    } catch let error as Failure where error.interrupted && upload && profile.kind.usesFTP {
      #if DEBUG
        remote.onWriteStage?("initialListInterrupted")
      #endif
      try check()
      clear()
      return try canonical(path)
    }
  }

  @discardableResult
  package func apply(
    _ change: Change, to path: String, expected: Data? = nil, baseline: Data? = nil,
    ifMatch: String? = nil, conditions: HTTPConditions? = nil, session: UInt64? = nil,
    journal: Journal? = nil, moveRoot: URL = Journal.root,
    progress: UploadReporter? = nil, reviewedParent: String? = nil, reviewedSource: Entry? = nil,
    vault: S3VaultWriteScope? = nil, finderCreation: Bool = false
  ) async throws -> Entry? {
    guard profile.canWrite, !path.isEmpty, try pathParts(path).joined(separator: "/") == path else {
      throw Failure(L("Somente leitura."), 403)
    }
    let token = session ?? sessionGeneration
    // Keep the writer lease until final remote verification is done.
    defer { withExtendedLifetime(journal) {} }
    try checkSession(token)
    if case .recycleS3(_, let info, _) = change { try checkSession(info.session) }
    var paths = [path]
    switch change {
    case .move(let dest), .copyS3(let dest, _), .recycleS3(let dest, _, _),
      .trashDAV(let dest, _, _, _):
      guard !dest.isEmpty, try pathParts(dest).joined(separator: "/") == dest else {
        throw Failure(L("Destino indisponível."), 412)
      }
      paths.append(dest)
    default: break
    }
    // Even an empty marker belongs to an operation. Finder mutations
    // must not sidestep the recovery checks by targeting its private name.
    if profile.kind.usesRename
      && paths.contains(where: {
        $0.remoteParts.contains { $0.lowercased().hasPrefix("mountly-lock-") }
      })
    {
      throw ClaimWitness.uncertain
    }
    if let reviewedSource {
      guard profile.kind == .s3, reviewedParent != nil, journal == nil else {
        throw FolderComparison.changed
      }
      switch change {
      case .put(_, nil) where !reviewedSource.directory && expected?.count == 32: break
      case .mkdir where reviewedSource.directory: break
      default: throw FolderComparison.changed
      }
    }
    let reservations = paths
    var outcome = FileHistory.Result.needsReview
    var verifiedVersion: String?
    defer {
      if fileHistory.enabled {
        let action: FileHistory.Action =
          switch change {
          case .put: .upload
          case .mkdir: .directory
          case .move: .move
          case .delete: .delete
          case .copyS3: .copy
          case .recycleS3: .trash
          case .trashDAV(_, _, let restoring, _): restoring ? .copy : .trash
          }
        fileHistory.record(
          action, outcome, path: path, to: reservations.dropFirst().first, version: verifiedVersion)
      }
    }
    let ticket = try MutationGuard.shared.reserve(profile, paths)
    defer { MutationGuard.shared.release(ticket) }
    let snapshot: UploadSnapshot?
    if case .put(let file, _) = change {
      let started = ContinuousClock.now
      defer { health.recordPhase(.staging, started.duration(to: .now)) }
      // The expected digest comes from the receiving stream or the user's
      // reviewed snapshot. Validate the staged file before any remote mutation.
      let staged =
        try journal?.files.snapshot(file, progress: progress)
        ?? UploadSnapshot(file, progress: progress, reviewed: reviewedSource)
      guard expected == nil || expected == staged.digest else {
        throw reviewedSource == nil ? UploadSnapshot.changed : FolderComparison.changed
      }
      snapshot = staged
    } else {
      snapshot = nil
    }
    let content = snapshot?.digest
    progress?.step(.checkingDestination).update(0, of: nil)
    let published = try await runMutation(session: token) { s, beforeWrite in
      #if DEBUG
        if snapshot != nil { s.remote.onWriteStage?("preflight") }
      #endif
      s.clear()
      defer { s.clear() }
      try beforeWrite()
      let preflight = content == nil ? nil : ContinuousClock.now
      var publishing: ContinuousClock.Instant?
      defer {
        if let preflight {
          let finished = ContinuousClock.now
          s.health.recordPhase(.preflight, preflight.duration(to: publishing ?? finished))
          if let publishing {
            s.health.recordPhase(.publication, publishing.duration(to: finished))
          }
        }
      }
      let resolved: String
      let vaultListing: S3VaultListing?
      if let vault {
        guard s.profile.acceptsS3Vault, s.activeCatalog == nil,
          let reviewedParent, reviewedSource != nil
        else { throw FolderComparison.changed }
        // The recursive listing proves the identity of every prior file,
        // the existence of all required parents and the absence of the
        // first new component. Keep this evidence private to the mutation.
        let fresh = try vault.checked(
          using: s.remote, siblings: s.listCanonical("").0, check: beforeWrite)
        try fresh.requireVacancy(path, under: reviewedParent)
        vaultListing = fresh
        resolved = path
      } else {
        vaultListing = nil
        resolved =
          try reviewedSource == nil
          ? s.initialPath(path, upload: content != nil, check: beforeWrite)
          : s.canonical(path, reviewing: true)
      }
      if let reviewedParent, vaultListing == nil {
        // A missing prefix can resolve to the same spelling that a
        // brand new key would get. Require the pre-existing parent too.
        guard s.profile.kind == .s3, resolved.utf8.elementsEqual(path.utf8),
          reviewedParent.isEmpty || path.utf8.starts(with: (reviewedParent + "/").utf8),
          try s.lookup(reviewedParent)?.directory == true
        else { throw Failure(L("O destino mudou durante o envio."), 412) }
        if reviewedSource != nil {
          // Every component until this parent was either reviewed or
          // created and confirmed by this batch. Reject a fresh sibling
          // that would silently adopt somebody else's new prefix.
          let depth = reviewedParent.remoteParts.count
          let parts = path.remoteParts
          guard depth < parts.count else { throw FolderComparison.changed }
          let name = parts[depth]
          guard try s.listCanonical(reviewedParent).1[name] == nil else {
            throw FolderComparison.changed
          }
        }
        if !reviewedParent.isEmpty || (reviewedSource != nil && !s.profile.root.remoteParts.isEmpty)
        {
          // Versioned providers can keep advertising a CommonPrefix after
          // its last live key disappeared. Ask for one actual object.
          _ = try s.remote.bucketPage(
            reviewedParent, token: "", limit: 1, requirePrefix: true, flat: true)
        }
      }
      let path = resolved
      try beforeWrite()
      // Reject a failed Finder condition before reserving a remote name.
      // Recheck below against the snapshot taken after the reservation.
      if let conditions, conditions.needsCurrentEntry, s.profile.kind.usesRename {
        try conditions.require(s.lookup(path))
      }
      // The first fresh listing precedes even a remote name reservation.
      let editor = content == nil ? nil : EditorSignal(path, profile: s.profile)
      try editor?.check(s.folders[parent(path)])
      var names: WriteLocations?
      if let journal {
        guard let content, case .put(let file, let prior) = change, file == journal.file,
          journal.destination == s.profile.recoveryTarget(path)
        else { throw Failure(L("Pendência incompatível."), 412) }
        if s.profile.kind.usesRename || s.profile.kind == .dav {
          let companion: WriteLocations.Companion?
          if finderCreation, prior?.size == 0, snapshot?.size != 0 {
            companion = .empty
          } else if finderCreation, prior?.name.hasPrefix("._") == true {
            companion = .metadata
          } else {
            companion = nil
          }
          names = try journal.saveLocations(
            profile: s.profile, path: path, replacing: prior != nil, content: content,
            companion: companion)
        }
      }
      let targets = reservations.count == 1 ? [path] : try reservations.map { try s.canonical($0) }
      let check = { try s.checkSession(token) }
      try beforeWrite()
      // For a single upload the same fresh post-MKD listing proves both
      // claim ownership and destination state. Multi-path work still needs a
      // new snapshot after the last claim. Never reuse the pre-MKD cache.
      let singleUpload = content != nil && targets.count == 1 && s.profile.kind.usesRename
      let claims = try s.remote.reserveNames(targets, owner: names?.claim, check: check) { folder in
        guard singleUpload else { return try s.remote.list(folder) }
        s.clear()
        try beforeWrite()
        guard try s.canonical(folder).utf8.elementsEqual(folder.utf8) else {
          throw Failure(L("O destino mudou durante o envio."), 412)
        }
        try beforeWrite()
        return try s.listCanonical(folder).0
      }
      defer { s.remote.releaseNames(claims, check: check) }
      try beforeWrite()
      if !singleUpload && !claims.isEmpty { s.clear() }
      let current: Entry?
      if let vaultListing {
        guard claims.isEmpty else { throw FolderComparison.changed }
        current = vaultListing.entries[path]
      } else {
        current = try s.lookup(path)
      }
      try editor?.check(s.folders[parent(path)])
      try beforeWrite()
      try conditions?.require(current)
      if let file = conditions?.finderFile {
        guard file.session == token, file.path.utf8.elementsEqual(resolved.utf8) else {
          throw Failure(L("Destino modificado."), 412)
        }
        if let pair = conditions?.finderMove?.companion {
          guard case .move(let dest) = change, pair.archive == dest,
            pair.path.utf8.elementsEqual(path.utf8)
          else { throw Storage.deleteBlocked }
          try pair.verifyPair(
            remote: s.remote, session: ReadSession(owner: s, generation: token),
            lookup: s.lookup, check: check)
        }
        if let save = conditions?.finderMove?.save {
          guard case .move(let dest) = change, dest == save.target else {
            throw FinderVersions.documentChanged
          }
          try save.requireStage(resolved, file: file, as: s.canonical(dest), on: s.remote)
        }
        if let digest = file.digest {
          let observed: Data
          if conditions?.finderMove != nil {
            observed = try s.remote.publicationDigest(
              resolved, entry: file.entry, reading: ReadSession(owner: s, generation: token),
              check: check)
          } else {
            observed = try s.remote.digest(resolved, entry: file.entry, check: check)
          }
          guard observed == digest else {
            throw Failure(L("Destino modificado."), 412)
          }
        } else if s.profile.kind != .s3 || !file.entry.versioned {
          throw Failure(L("Destino modificado."), 412)
        }
        try beforeWrite()
      }
      if let ifMatch {
        guard let current,
          ifMatch == "*" || (current.versioned && current.etag.utf8.elementsEqual(ifMatch.utf8))
        else {
          throw Failure(L("Destino modificado."), 412)
        }
      }
      switch change {
      case .put(let file, let previous):
        guard let snapshot, let content, let leaf = path.remoteName,
          previous == current, current?.directory != true,
          previous?.name.utf8.elementsEqual(leaf.utf8) != false,
          current?.name.utf8.elementsEqual(leaf.utf8) != false
        else {
          throw Failure(L("Destino modificado."), 412)
        }
        if let previous {
          try s.remote.requireDAVWriteAccess(path, matching: previous)
          try beforeWrite()
        }
        publishing = .now
        let folder = parent(path)
        let browsing = UploadReads(
          path, session: token, directory: folder,
          entries: s.folders[folder]?.entries, claim: claims.first?.remoteName,
          folderInfo: s.cachedEntry(folder))
        s.foreground.set(browsing)
        defer {
          s.foreground.set(nil)
          // Finish tearing down on the auxiliary queue, never while
          // holding a lock or the writer's connection.
          if let reader = browsing.currentReader {
            reader.queue.async { reader.remote.disconnect() }
          }
        }
        s.remote.track(progress?.sender(size: snapshot.size))
        defer { s.remote.track(nil) }
        try s.remote.put(
          path, source: file, previous: previous, snapshot: snapshot, baseline: baseline,
          locations: names, journalFiles: journal?.files,
          recordOriginal: { size, digest in
            guard let journal else { return }
            guard let names else { throw Failure(L("Registro incompleto.")) }
            try journal.recordPrevious(
              profile: s.profile, transaction: names.transaction,
              edit: content, size: size, digest: digest)
          }
        ) { try s.checkSession(token) }
        if let package = conditions?.packageMember, let previous {
          guard let backup = names?.backup else { throw FinderVersions.documentChanged }
          try package.displaced(resolved, backup: backup, old: previous, digest: baseline)
        }
        if let folder = conditions?.finderSaveFolder, let backup = names?.backup, let previous {
          if previous.size == 0 && snapshot.size > 0 {
            folder.displaced(backup)
          } else {
            folder.displaced(backup, previous: previous, digest: baseline)
          }
        }
      case .mkdir:
        guard current == nil else { throw Failure(L("Já existe."), 405) }
        try s.remote.mkdir(path, saving: conditions?.finderSaveFolder)
      case .delete:
        guard let e = current else { throw Failure(L("Item inexistente."), 404) }
        if let folder = conditions?.finderSaveFolder {
          guard e.directory else { throw Self.deleteBlocked }
          try folder.removeMarker(at: path, on: s.remote, check: check)
          break
        }
        if e.directory, try !s.listing(path).entries.isEmpty {
          throw Failure(L("Pasta não vazia."), 409)
        }
        try s.remote.requireDAVWriteAccess(path, matching: e)
        try s.checkSession(token)
        try s.remote.delete(path, entry: e) { try s.checkSession(token) }
      case .trashDAV(let dest, let reviewed, let restoring, let delivered):
        let original = restoring ? dest : path
        let retained = restoring ? path : dest
        guard s.profile.kind == .dav, !s.profile.usesLocalDisk, current == reviewed,
          S3Trash.original(original) == nil,
          S3Trash.original(retained)?.utf8.elementsEqual(original.utf8) == true,
          try s.lookup(dest) == nil, try s.canonical(dest).utf8.elementsEqual(dest.utf8)
        else { throw Self.deleteBlocked }
        try s.remote.requireDAVWriteAccess(path, matching: reviewed)
        try s.checkSession(token)
        try s.remote.trashDAV(
          path, to: dest, entry: reviewed, restoring: restoring, delivered: delivered
        ) {
          try s.checkSession(token)
        }
      case .recycleS3(let dest, let info, let delivered):
        guard s.profile.kind == .s3, !s.profile.usesLocalDisk, current == info.entry,
          info.path.utf8.elementsEqual(path.utf8),
          info.target == s.profile.recoveryTarget(path), S3Trash.original(path) == nil,
          S3Trash.original(dest)?.utf8.elementsEqual(path.utf8) == true,
          try s.lookup(dest) == nil, try s.canonical(dest).utf8.elementsEqual(dest.utf8)
        else { throw S3Trash.unavailable }
        try s.checkSession(token)
        try s.remote.recycle(
          info, to: dest, delivered: delivered, reading: ReadSession(owner: s, generation: token)
        ) { try s.checkSession(token) }
      case .copyS3(let dest, let reviewed):
        guard s.profile.kind == .s3, !reviewed.directory, reviewed.versioned,
          current == reviewed, try s.lookup(parent(dest))?.directory == true,
          try s.lookup(dest) == nil
        else { throw Failure(L("Destino indisponível."), 412) }
        try s.checkSession(token)
        try s.remote.copyS3(path, s.canonical(dest), entry: reviewed) { try s.checkSession(token) }
      case .move(let dest):
        let save = conditions?.finderMove?.save
        let existing = try s.lookup(dest)
        if let package = conditions?.packagePublication {
          // The editor has closed every member. Seal the export even if
          // another writer has occupied the destination in the meantime.
          try package.require(resolved, at: dest, generation: token, on: s.remote)
          guard current?.directory == true, existing == nil, save == nil, conditions?.finderMove != nil,
            let name = dest.remoteName, try s.lookup(parent(dest).appendingRemote("._" + name)) == nil
          else { throw FinderVersions.documentChanged }
          try package.verify(resolved, on: s.remote, check: check)
        }
        guard let e = current, existing == nil || save != nil
        else { throw Failure(L("Destino indisponível."), 412) }
        if e.directory, conditions?.finderMove != nil,
          FinderDocumentSave.displacesDirectory(path, to: dest)
        {
          throw FinderDocumentSave.WouldDisplacePackage()
        }
        let target = try s.canonical(dest)
        try s.remote.requireDAVWriteAccess(path, matching: e)
        try s.checkSession(token)
        if let folder = conditions?.finderSaveFolder {
          try folder.retire(path, entry: e, to: target, on: s.remote, check: check)
          break
        }
        let moveRead = ReadSession(owner: s, generation: token)
        let confirmed: Entry?
        if let existing {
          guard let save, let content = conditions?.finderFile?.digest else {
            throw FinderVersions.documentChanged
          }
          var sidecar: Entry?
          if let pair = save.associated {
            guard pair.path == target, try s.lookup(pair.archive) == nil else {
              throw FinderVersions.documentChanged
            }
            try pair.verifyPair(
              remote: s.remote, session: moveRead, lookup: s.lookup, check: check)
          } else if let key = FinderAtomicCompanion.sidecar(target) {
            sidecar = try s.lookup(key)
          }
          confirmed = try save.replace(
            path, staged: e, with: content, at: target, old: existing,
            sidecar: sidecar, on: s.remote, using: (moveRoot, moveRead), check: check)
        } else {
          guard save?.associated?.witness == nil else { throw FinderVersions.documentChanged }
          _ = try save?.review(target, current: nil, session: token)
          confirmed = try s.remote.move(
            path, target, entry: e, moveContext: (moveRoot, moveRead), check: check)
        }
        if e.directory, conditions?.finderMove != nil {
          try s.remote.confirmDirectoryMove(resolved, to: target, check: check)
          if let package = conditions?.packagePublication {
            #if DEBUG
              s.remote.onWriteStage?("packageRenamed")
            #endif
            try package.verify(target, on: s.remote, check: check)
          }
          FinderReservations(profile: s.profile, root: moveRoot).relocated(resolved, to: target)
        }
        if let transfer = conditions?.finderMove, let original = transfer.file {
          // S3 has already verified both paths and the destination's
          // content. A rename on another service needs fresh evidence.
          if let confirmed {
            try transfer.confirm(target, entry: confirmed)
          } else {
            try s.checkSession(token)
            s.clear()
            guard let landed = try s.lookup(target), !landed.directory, landed.size == e.size,
              try s.lookup(path) == nil, let expected = original.digest,
              try s.remote.publicationDigest(target, entry: landed, reading: moveRead, check: check) == expected
            else { throw Failure(L("Destino modificado."), 412) }
            try s.checkSession(token)
            try transfer.confirm(target, entry: landed)
          }
        }
      }
      return path
    }
    try checkSession(token)
    guard let content else {
      outcome = .acknowledged
      return nil
    }
    let verifying = ContinuousClock.now
    defer { health.recordPhase(.verification, verifying.duration(to: .now)) }
    #if DEBUG
      try await run { $0.remote.onWriteStage?("verifying") }
    #endif
    // A success status alone does not authorize discarding a journal.
    // The reviewed PUT already used a fresh tree and If-None-Match. Pin
    // this readback to its exact key and ETag, then walk the whole path
    // again after the GET before accepting the file or starting another.
    let uploaded: Entry
    if reviewedSource != nil {
      uploaded = try await run { store in
        try store.checkSession(token)
        let observed = try store.remote.publishedObject(published)
        guard observed.size == reviewedSource?.size else { throw FolderComparison.changed }
        try store.checkSession(token)
        return observed
      }
    } else {
      uploaded = try await publishedEntry(published, session: token, beforeRead: true)
    }
    guard uploaded.size == snapshot?.size,
      profile.kind != .s3 || (uploaded.versioned && uploaded.etag.utf8.count > 2)
    else { throw Failure(L("O destino mudou durante o envio."), 412) }
    guard
      try await Data(
        readback(
          published, entry: uploaded, exactPath: profile.kind == .s3, session: token,
          progress: progress)) == content
    else {
      throw Failure(L("O conteúdo enviado não foi confirmado. A cópia local foi preservada."), 502)
    }
    #if DEBUG
      try await run { $0.remote.onWriteStage?("checkedBytes") }
    #endif
    let confirmed = try await publishedEntry(
      published, session: token, reviewing: reviewedSource != nil, vault: vault)
    guard confirmed.matchesExactly(uploaded) else {
      throw Failure(L("O destino mudou durante o envio."), 412)
    }
    if case .put(_, let previous) = change,
      let selection = profile.uploadClass(replacing: previous != nil),
      try await storageClass(published, entry: uploaded) != selection.rawValue
    {
      throw S3StorageClass.mismatch
    }
    try checkSession(token)
    if fileHistory.enabled { verifiedVersion = content.base64EncodedString() }
    outcome = .confirmed
    return uploaded
  }
}

extension Storage {
  /// Preview and release both take a nonblocking OS lock and read the
  /// directory uncached. No operation replays a write or restores a name.
  @concurrent package func reviewClaim(_ item: PendingUpload) async throws -> ClaimReview {
    try await checkClaim(item, releasing: nil)
  }
  @concurrent package func releaseClaim(_ review: ClaimReview) async throws {
    _ = try await checkClaim(review.item, releasing: review)
  }

  private func checkClaim(_ item: PendingUpload, releasing review: ClaimReview?) async throws
    -> ClaimReview
  {
    let approval = review?.session ?? currentSession
    try checkSession(approval)
    guard item.matches(profile), profile.kind.usesRename,
      let locations = item.locations, let claim = locations.reservation,
      let witness = locations.witness, locations.issuer == profile.writerCode,
      let claimID = locations.claim, item.path.utf8.elementsEqual(locations.path.utf8),
      try pathParts(item.path).joined(separator: "/") == item.path,
      !item.path.isEmpty
    else { throw ClaimWitness.uncertain }
    let token = approval.generation
    let ticket = try MutationGuard.shared.reserve(profile, [item.path, claim])
    defer { MutationGuard.shared.release(ticket) }
    let lock = try ClaimWitness(folder: item.id, create: false)
    defer { lock.finishReview() }
    guard lock.identity == witness, try PendingUpload(folder: item.id) == item,
      try item.hasVerifiedPayload()
    else { throw ClaimWitness.uncertain }
    try Task.checkCancellation()
    return try await run { s in
      try s.checkSession(token)
      s.clear()
      defer { s.clear() }
      guard try s.canonical(item.path).utf8.elementsEqual(item.path.utf8) else {
        throw ClaimWitness.uncertain
      }
      let parentPath = parent(item.path)
      // canonical() has just refreshed this directory from the server.
      let candidates = try s.listing(parentPath).entries
      let prefix = WriteLocations.prefix(item.path)
      let markers = candidates.filter { $0.name.hasPrefix(prefix) }
      guard markers.count == 1, let owned = markers.first, owned.directory,
        owned.name
          == WriteLocations.marker(item.path, claim: claimID, issuer: s.profile.writerCode),
        try s.remote.list(claim).isEmpty
      else { throw ClaimWitness.uncertain }
      func lookup(_ name: String?) -> Entry? {
        guard let name else { return nil }
        return candidates.first {
          parentPath.appendingRemote($0.name).utf8.elementsEqual(name.utf8)
        }
      }
      let result = ClaimReview(
        item: item, marker: claim, owner: s.profile.writerCode, directory: owned,
        original: lookup(item.path), backup: lookup(locations.backup),
        temporary: lookup(locations.temporary), session: approval)
      try s.checkSession(token)
      guard let review else { return result }
      guard review == result, try PendingUpload(folder: item.id) == item,
        item.locations?.reservation == claim, ClaimWitness.stillOwns(item.id, identity: witness)
      else { throw ClaimWitness.uncertain }
      // FTP RMD and SFTP rmdir are nonrecursive even if data appeared
      // after the empty check. Never issue DELE, MOVE or a recursive DELETE.
      try s.checkSession(token)
      try s.remote.delete(claim, entry: owned)
      try s.checkSession(token)
      guard try !s.remote.list(parentPath).contains(where: { $0.name == owned.name }) else {
        throw ClaimWitness.uncertain
      }
      return result
    }
  }
}

extension Storage {
  func executeBucketCopy(_ plan: BucketCopy) async throws -> Entry {
    guard self === plan.output else { throw Failure(L("Conexões S3 incompatíveis.")) }
    let sourceAccount = try await plan.source.run { origin in
      try plan.check()
      origin.clear()
      let path = try origin.canonical(plan.path)
      guard path.utf8.elementsEqual(plan.path.utf8),
        let current = try origin.lookup(path), current == plan.entry,
        current.etag.utf8.elementsEqual(plan.entry.etag.utf8)
      else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
      return origin.remote.account
    }
    return try await run { target in
      try plan.check()
      target.clear()
      defer { target.clear() }
      let path = try target.canonical(plan.target)
      guard path.utf8.elementsEqual(plan.target.utf8),
        try target.lookup(parent(path))?.directory == true, try target.lookup(path) == nil
      else { throw Failure(L("Destino indisponível."), 412) }
      // Never use a handle owned by another queue. This temporary reader
      // keeps the source account, its bandwidth policy and its counters.
      let reader = Remote(sourceAccount, health: plan.source.health)
      defer {
        plan.source.versionTraffic.withLock {
          $0.requests += reader.requests
          $0.bytes += reader.readBytes
        }
      }
      try plan.check()
      return try target.remote.copyS3(plan.path, path, entry: plan.entry, from: reader) {
        try plan.check()
      }
    }
  }
}

extension Storage {
  func batchNameTransport(_ session: Session) async throws -> BatchNameTransport {
    guard profile.batchNameOperation != nil else { throw BatchNameFolder.unavailable }
    try Task.checkCancellation()
    return try await run { store in
      try store.checkSession(session)
      let permit =
        store.memory.permitsParallelRead
          && store.readPolicy.allowsParallel(power: store.reducedPower)
        ? AuxiliaryRead(store.profile) : nil
      return BatchNameTransport(owner: store, session: session, from: store.remote, permit: permit)
    }
  }

  func onBatchNameQueue<T: Sendable>(_ operation: @escaping @Sendable (Remote) throws -> T)
    async throws -> T
  {
    try await run { try operation($0.remote) }
  }
}
