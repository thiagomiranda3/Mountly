import CMount
import CryptoKit
import Foundation

extension Bridge {
  /// Reopen the original sector layout before attaching its shadow. Rebuilding
  /// from today's listing could map a saved block to an entirely different file.
  @concurrent package static func editing(
    _ storage: Storage, base: URL = EditSession.root, journals: URL = Journal.root,
    session generation: UInt64? = nil,
    approve: @Sendable (EditSession.OfflinePlan, Bool) async -> Bool = { _, _ in true },
    progress: @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws -> Bridge {
    let token = generation ?? storage.sessionGeneration
    let session = try EditSession(storage: storage, base: base, journals: journals)
    do {
      let image = try await session.open(session: token, approve: approve, progress: progress)
      return try Bridge(storage, image: image, edits: session, journalRoot: journals)
    } catch {
      // No bridge escaped. Cancellation must allow immediate retry even
      // when the failed asynchronous frame has not been collected yet.
      session.abandonOpening()
      throw error
    }
  }
}

private func digest(_ data: Data) -> String {
  lowerHex(SHA256.hash(data: data))
}
func writeState<T: Encodable>(_ state: T, to url: URL) throws {
  let encoder = PropertyListEncoder()
  encoder.outputFormat = .binary
  try encoder.encode(state).write(to: url, options: .atomic)
  let f = try FileHandle(forWritingTo: url)
  defer { try? f.close() }
  try f.synchronize()
}

package actor EditSession {
  package static let root: URL = {
    #if DEBUG || MOUNTLY_BENCH
      if CommandLine.arguments.contains("--smoke-test") {
        return FileManager.default.temporaryDirectory.appendingPathComponent(
          "Mountly-" + UUID().uuidString)
      }
    #endif
    return URL.applicationSupportDirectory.appendingPathComponent(
      "Mountly/Disks", isDirectory: true)
  }()
  package static func directory(_ id: UUID) -> URL {
    root.appendingPathComponent(id.uuidString, isDirectory: true)
  }
  package static func exists(_ id: UUID) -> Bool {
    FileManager.default.fileExists(atPath: directory(id).appendingPathComponent("base.plist").path)
  }
  private struct MountPoint: Codable, Equatable {
    let path: String
    let device: dev_t
    let inode: ino_t
    let shadow: ShadowIntegrity?

    func refers(to url: URL) -> Bool {
      Mount.samePoint(URL(filePath: path, directoryHint: .isDirectory), url)
    }
  }
  private var liveShadow: LiveShadow?
  private var checkedShadow: ShadowIntegrity.Identity?
  private var checkedPoint: MountPoint?
  private var reservation: MountPoint?
  private static func priorPoint(in directory: URL) throws -> MountPoint? {
    let url = directory.appendingPathComponent("mount-point.plist")
    var s = stat()
    guard lstat(url.path, &s) == 0 else {
      guard errno == ENOENT else { throw DiskAttachments.unavailable }
      return nil
    }
    let point = try DiskState.read(MountPoint.self, from: url, maximumBytes: 64 * 1024) {
      $0.shadow == nil
    }
    guard point.path.hasPrefix("/"), !point.path.utf8.contains(0) else {
      throw DiskAttachments.unavailable
    }
    let path = URL(fileURLWithPath: point.path, isDirectory: true)
    if try MountTable.contains(path) {
      throw Failure(
        L("A montagem anterior continua ativa. Ejete o disco no Finder e tente novamente."))
    }
    if lstat(point.path, &s) == 0 {
      guard point.device == s.st_dev else { throw DiskAttachments.unavailable }
    } else if errno != ENOENT {
      throw DiskAttachments.unavailable
    }
    return point
  }

  private static func ensureDetached(_ prior: MountPoint?, in directory: URL) async throws {
    let shadow = directory.appendingPathComponent("writes.shadow", isDirectory: false)
    var s = stat()
    guard lstat(shadow.path, &s) == 0 else {
      if errno == ENOENT, prior == nil || prior?.shadow == .writing { return }
      throw DiskAttachments.unavailable
    }
    guard s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1 else { throw ShadowIntegrity.damaged }
    let inventory = try await DiskAttachments.current()
    try inventory.requireDetached(shadow)
    try Task.checkCancellation()
    guard try priorPoint(in: directory) == prior else { throw DiskAttachments.unavailable }
  }

  // Recover only our own empty mount point left after a process exit.
  // A replacement directory or a symlink must never be reused.
  func reserveMount(_ point: URL) throws {
    // Store the spelling used to create and mount the directory. A
    // Foundation-standardized /private/var path may change after mkdir.
    guard MountTable.localPath(point) != nil else { throw invalid }
    let path = point.path
    var s = stat()
    // Preparing originals can take a long time. Reject changes since open.
    guard mount == nil, reservation == nil, try Self.priorPoint(in: directory) == checkedPoint,
      try ShadowIntegrity.identity(shadow) == checkedShadow
    else {
      throw ShadowIntegrity.damaged
    }
    if mkdir(path, 0o700) != 0 {
      guard errno == EEXIST, let old = try Self.priorPoint(in: directory),
        old.refers(to: point), lstat(path, &s) == 0, s.st_dev == old.device, s.st_ino == old.inode,
        s.st_mode & S_IFMT == S_IFDIR, s.st_uid == geteuid(),
        try FileManager.default.contentsOfDirectory(atPath: path).isEmpty
      else {
        throw Failure(L("Já existe."), 409)
      }
    }
    guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { throw invalid }
    let claim = MountPoint(path: path, device: s.st_dev, inode: s.st_ino, shadow: .writing)
    do {
      try DiskState.write(claim, to: directory.appendingPathComponent("mount-point.plist"))
      reservation = claim
    } catch {
      if Self.matchesDirectory(claim) { rmdir(path) }
      throw error
    }
  }

  private static func matchesDirectory(_ point: MountPoint) -> Bool {
    var state = stat()
    return lstat(point.path, &state) == 0 && state.st_mode & S_IFMT == S_IFDIR
      && state.st_dev == point.device && state.st_ino == point.inode && state.st_uid == geteuid()
  }

  // Once the helper may have written a sector the previous proof must
  // never be reinstated, even when mounting failed.
  func releaseUnstarted(_ point: URL) throws {
    guard let claim = reservation, mount == nil, claim.refers(to: point),
      try Self.priorPoint(in: directory) == claim, Self.matchesDirectory(claim),
      try ShadowIntegrity.identity(shadow) == checkedShadow
    else { throw ShadowIntegrity.damaged }
    if let checkedPoint, case .closed = checkedPoint.shadow {
      try DiskState.write(checkedPoint, to: directory.appendingPathComponent("mount-point.plist"))
    }
    reservation = nil
    if Self.matchesDirectory(claim) { rmdir(claim.path) }
  }

  /// Called only after diskutil confirmed ejection, never on a mere unmount notification.
  package func sealAfterEjection(_ point: URL) throws {
    guard let mount, Mount.samePoint(mount, point),
      let old = try Self.priorPoint(in: directory), old == reservation,
      old.refers(to: point), old.shadow == .writing,
      let identity = try ShadowIntegrity.identity(shadow)
    else { throw invalid }
    try checkShadow()
    self.mount = nil
    device = nil
    let proof = try ShadowIntegrity.capture(shadow, identity)
    let closed = MountPoint(path: old.path, device: old.device, inode: old.inode, shadow: proof)
    try DiskState.write(closed, to: directory.appendingPathComponent("mount-point.plist"))
    checkedPoint = closed
    checkedShadow = identity
    reservation = nil
  }

  @concurrent package static func trash(_ id: UUID) async throws {
    let folder = directory(id)
    let fd = Darwin.open(
      folder.appendingPathComponent("session.lock").path,
      O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Failure(L("Disco de edição em uso ou indisponível.")) }
    defer { claim_unlock_and_close(fd) }
    let prior = try priorPoint(in: folder)
    try await ensureDetached(prior, in: folder)
    var locked = stat()
    var current = stat()
    guard fstat(fd, &locked) == 0, locked.st_mode & S_IFMT == S_IFREG,
      lstat(folder.appendingPathComponent("session.lock").path, &current) == 0,
      locked.st_ino == current.st_ino, locked.st_dev == current.st_dev
    else { throw DiskAttachments.unavailable }
    try Task.checkCancellation()
    try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
  }
  #if DEBUG || MOUNTLY_BENCH
    /// Seed a brand new disposable workspace using the old exFAT geometry.
    /// Smoke tests use a separate temporary application root.
    @concurrent package static func seedLegacyFixture(
      _ client: Storage, base: URL, journals: URL
    ) async throws {
      let p = client.profile
      guard p.host == "127.0.0.1", p.writableDisk,
        base != root || CommandLine.arguments.contains("--smoke-test")
      else { throw DiskExpansion.damaged }
      let fresh = try await LocalImage.build(client, journalRoot: journals)
      let image = try fresh.legacyTestImage(label: p.name)
      let destination = base.appendingPathComponent(p.id.uuidString)
      try FileManager.default.createDirectory(
        at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      guard !image.isHFS, mkdir(destination.path, 0o700) == 0 else { throw DiskExpansion.damaged }
      let seed = try EditSession(storage: client, base: base, journals: journals)
      try withExtendedLifetime(seed) {
        try DiskState.write(
          Base(target: diskTarget(p), image: image, sealed: true),
          to: destination.appendingPathComponent("base.plist"))
      }
    }
  #endif

  private struct Base: Codable {
    let target: String
    let image: LocalImage
    let sealed: Bool?
  }
  struct Revision: Codable, Sendable {
    let local: Stamp
    let remote: Entry
    let content: Data
    var retained: UUID?
    var attributes: Data?
  }
  struct Stamp: Codable, Equatable, Sendable {
    let bytes: Int64, seconds: Int, nanos: Int
    init(_ s: stat) {
      self.init(bytes: s.st_size, time: s.st_mtimespec)
    }
    init(bytes: off_t, time: timespec) {
      self.bytes = bytes
      seconds = time.tv_sec
      nanos = time.tv_nsec
    }
  }
  package struct Change: Identifiable, Sendable {
    package let path: String
    package let isNew: Bool
    package var id: String { path }
    package var bytes: Int64 { stamp.bytes }
    let stamp: Stamp
    package let previous: Entry?
    let inode: ino_t
    let session: UUID
    package let metadata: MacMetadata
    var reviewedContent: Data?
    var reviewedAttributes: Data?
    var automatic = false
    var event: UUID?
  }
  package nonisolated let drafts: DraftQueue
  let identity = UUID()
  let storage: Storage, journals: URL, directory: URL
  let selectionAnchor: CopyNode?
  private nonisolated let lock: ExclusiveLease
  fileprivate nonisolated func abandonOpening() { lock.finish() }
  #if DEBUG
    private var duringScan: (@Sendable (URL) throws -> Void)?
    func onNextReviewScan(_ action: @escaping @Sendable (URL) throws -> Void) {
      duringScan = action
    }

    nonisolated func duplicateSessionLock() -> Int32 {
      lock.duplicateForTest()
    }
  #endif
  private var mount: URL?
  private(set) var device: dev_t?
  private let openedAt = Int64(Date().timeIntervalSince1970)
  private(set) var attachmentTime: ClosedRange<Int64>?
  private(set) var sealed = true
  // Both dictionaries are captured by value for menu previews. Reject a
  // result if even a same-count update arrived while the scan was away.
  private(set) var reviewGeneration: UInt64 = 0
  var originalEntries = [String: Entry]() {
    didSet {
      originalDirectories = nil
      reviewGeneration &+= 1
    }
  }
  private(set) var hfs = false
  private var exFATDates = false
  var originalDirectories: [LocalImage.Directory]?
  var revisions = [String: Revision]() {
    didSet { reviewGeneration &+= 1 }
  }
  private lazy var reviewWorker = DispatchQueue(label: "Mountly.edit.review", qos: .utility)
  var publishing = false
  private var recentDrafts = [String: (UUID, Data, Data?)]()
  var preparing = false {
    didSet { reviewGeneration &+= 1 }
  }
  var comparing = false
  // Only allocate a file worker for an editing session that actually
  // exports or compares recovery data. Listing and sync never wait on it.
  lazy var recoveryWorker = DispatchQueue(label: "Mountly.recovery.disk", qos: .utility)
  lazy var recoveryCatalogWorker = DispatchQueue(
    label: "Mountly.recovery.index", qos: .userInitiated)
  var recoveryReaders = [URL: Int]()
  var container: String?
  nonisolated var shadow: URL { directory.appendingPathComponent("writes.shadow") }
  var ledger: URL { directory.appendingPathComponent("versions.plist") }
  private var listStaging: URL { directory.appendingPathComponent("ListStaging") }
  private var staging: URL { directory.appendingPathComponent("OfflineStaging") }
  var archive: URL { directory.appendingPathComponent("Originals") }
  nonisolated var changed: Failure {
    Failure(L("O arquivo mudou. Revise as alterações novamente."), 412)
  }
  nonisolated var invalid: Failure { Failure(L("O disco de edição não está disponível.")) }
  var target: String { Self.diskTarget(storage.profile) }

  static func diskTarget(_ p: Profile) -> String {
    digest(
      Data(
        [
          p.kind.rawValue, p.endpoint, String(p.port), p.destinationUser, p.root, p.bucket,
          p.region,
        ].joined(
          separator: "\0"
        ).utf8))
  }
  init(storage: Storage, base: URL, journals: URL) throws {
    guard storage.profile.writableDisk else { throw Failure(L("Somente leitura.")) }
    self.storage = storage
    self.journals = journals
    directory = base.appendingPathComponent(storage.profile.id.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = Darwin.open(
      directory.appendingPathComponent("session.lock").path,
      O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure(L("Disco de edição em uso ou indisponível.")) }
    lock = ExclusiveLease(fd)
    // Keep the optional selection library tied to the directory that
    // held the lease when the session opened. No idle descriptor.
    var current = stat()
    selectionAnchor =
      lstat(directory.path, &current) == 0 && current.st_mode & S_IFMT == S_IFDIR
      ? CopyNode(current) : nil
    drafts = try DraftQueue(directory)
  }
  enum ExpansionView { case source, newMap, verification }

  fileprivate func open(
    expansion: ExpansionView? = nil, session: UInt64? = nil,
    approve: @Sendable (OfflinePlan, Bool) async -> Bool,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws -> LocalImage {
    let token = session ?? storage.sessionGeneration
    let prior = try Self.priorPoint(in: directory)
    if let expansion {
      switch expansion {
      case .newMap:
        guard prior == nil, try ShadowIntegrity.identity(shadow) == nil else { throw invalid }
      case .source, .verification:
        guard case .closed = prior?.shadow else {
          throw Failure(L("Antes de continuar, monte o disco e ejete pelo Mountly."))
        }
      }
    }
    if prior?.shadow == nil || prior?.shadow == .writing {
      try await Self.ensureDetached(prior, in: directory)
    }
    checkedPoint = prior
    checkedShadow = try ShadowIntegrity.verify(shadow, against: prior?.shadow)
    if checkedShadow != nil, prior?.shadow == nil || prior?.shadow == .writing {
      // Legacy disks, interrupted sessions and Finder ejections require review.
      if !drafts.needsReview { try drafts.register(nil) }
    }
    let fm = FileManager.default
    try fm.createDirectory(
      at: archive, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // The session lock excludes another writer. This folder can only contain
    // unfinished downloads, never the shadow, journals or committed originals.
    if let selectionAnchor { ListStaging.recover(listStaging, anchor: selectionAnchor) }
    for unfinished in [staging, directory.appendingPathComponent("RecoveryStaging")] {
      if fm.fileExists(atPath: unfinished.path) { try fm.removeItem(at: unfinished) }
    }
    let url = directory.appendingPathComponent("base.plist")
    let image: LocalImage
    let previous = fm.fileExists(atPath: url.path)
    if expansion != nil && !previous { throw invalid }
    if previous {
      let saved = try DiskState.read(Base.self, from: url) { $0.sealed == nil && !$0.image.isHFS }
      sealed = saved.sealed == true
      guard saved.target == target else {
        throw Failure(L("Este disco pertence a outro destino. Restaure a conexão original."))
      }
      image = saved.image
      if fm.fileExists(atPath: ledger.path) {
        guard fm.fileExists(atPath: shadow.path) || expansion == .newMap else { throw invalid }
        revisions = try DiskState.read([String: Revision].self, from: ledger) { _ in !sealed }
      }
    } else {
      guard !fm.fileExists(atPath: shadow.path), !fm.fileExists(atPath: ledger.path) else {
        throw invalid
      }
      image = try await LocalImage.build(storage, session: token)
    }
    guard !image.isHFS || sealed else { throw invalid }
    hfs = image.isHFS
    exFATDates = image.exFATDates
    originalEntries = image.originals
    originalDirectories = image.directories
    for path in revisions.keys {
      if let entry = originalEntries[path] {
        let url = Self.savedFile(archive, path)
        let attrs = try url.resourceValues(forKeys: [
          .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink == false,
          attrs.fileSize.map(Int64.init) == entry.size
        else { throw invalid }
      }
    }
    if expansion != nil {
      guard sealed, try missingOriginals().isEmpty else {
        throw Failure(L("Prepare todos os originais offline antes de alterar o disco."))
      }
      container = image.container
      await image.useOriginals(in: archive, sealed: true, offlineOnly: true)
      return image
    }
    // Do not bind an unmounted profile to a new snapshot until the user
    // has approved its cost. Keep approved batches resumable after failure.
    let paths = try missingOriginals().filter {
      storage.profile.historyOnly || originalEntries[$0]?.versioned == false
    }
    if !previous, let capacity = storage.profile.editCapacity, capacity != .standard {
      let estimate = try plan(for: paths)
      try capacity.check(available: estimate.available, originals: estimate.bytes)
    }
    if !paths.isEmpty {
      let estimate = try plan(for: paths)
      guard estimate.fits else { throw Failure(L("Espaço insuficiente no Mac."), 507) }
      try storage.checkReadSession(token)
      guard await approve(estimate, fm.fileExists(atPath: shadow.path)) else {
        throw CancellationError()
      }
    }
    try Task.checkCancellation()
    // A sealed disk with all required originals opens entirely offline.
    // A new map or a missing batch belongs to the approved session.
    let needsSession = !previous || !paths.isEmpty
    if needsSession { try storage.checkReadSession(token) }
    if !previous { try DiskState.write(Base(target: target, image: image, sealed: true), to: url) }
    if !paths.isEmpty {
      try await materialize(
        paths.sorted(), session: token, control: DownloadControl(), progress: progress)
    }
    container = image.container
    await image.useOriginals(in: archive, sealed: sealed)
    if needsSession { try storage.checkReadSession(token) }
    return image
  }
  func requireClosedForExpansion() throws {
    guard let old = try Self.priorPoint(in: directory), case .closed = old.shadow else {
      throw Failure(L("Antes de continuar, monte o disco e ejete pelo Mountly."))
    }
  }

  func expansionBridge(_ view: ExpansionView) async throws -> Bridge {
    let image = try await open(expansion: view, approve: { _, _ in false }, progress: { _, _ in })
    return try Bridge(storage, image: image, edits: self, journalRoot: journals)
  }

  func writeExpandedBase(
    _ original: LocalImage, to capacity: EditCapacity, upgrading: Bool = false
  ) throws {
    let image = try original.expanded(
      label: storage.profile.name, to: capacity, upgrading: upgrading)
    try DiskState.write(
      Base(target: target, image: image, sealed: true),
      to: directory.appendingPathComponent("base.plist"), durable: true)
    // Events on the two private volumes are not an authoritative history.
    // Keep all old paths and require an explicit review after the migration.
    try drafts.register(nil)
  }

  func checkExpansionOriginals() throws {
    guard sealed, drafts.needsReview else { throw invalid }
    for (path, entry) in originalEntries where !entry.directory && entry.size > 0 {
      try Task.checkCancellation()
      _ = try OriginalIntegrity.digest(
        Self.savedFile(archive, path), size: entry.size, sealed: true)
    }
  }

  func checkExpansionSeal() throws {
    guard mount == nil, let point = try Self.priorPoint(in: directory),
      case .closed = point.shadow, try ShadowIntegrity.verify(shadow, against: point.shadow) != nil
    else { throw ShadowIntegrity.damaged }
    let fd = Darwin.open(shadow.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw invalid }
    defer { close(fd) }
    try RecoverySync.commit(fd)
  }

  func attached(_ url: URL) throws {
    var s = stat()
    guard lstat(url.path, &s) == 0, Mount.isImage(url, hfs: hfs),
      let live = try ShadowIntegrity.identity(shadow)
    else { throw invalid }
    liveShadow = LiveShadow(live)
    device = s.st_dev
    let attachedAt = Int64(Date().timeIntervalSince1970)
    attachmentTime = attachedAt >= openedAt ? openedAt...attachedAt : nil
    mount = url
    if !FileManager.default.fileExists(atPath: ledger.path) {
      try DiskState.write(revisions, to: ledger)
    }
  }

  static func savedIdentifier(_ path: String) -> SHA256.Digest {
    SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
  }
  static func savedName(_ path: String) -> String {
    lowerHex(savedIdentifier(path))
  }
  static func savedFile(_ folder: URL, _ path: String) -> URL {
    folder.appendingPathComponent(savedName(path))
  }
  /// A partial overwrite in the shadow can still depend on unchanged sectors
  /// of the old server file. Keep the exact old bytes before replacing it.
  static func original(
    in folder: URL, path: String, size: Int64, offset: Int, count: Int, sealed: Bool
  ) throws
    -> Data?
  {
    let url = savedFile(folder, path)
    let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
    if fd < 0 && errno == ENOENT { return nil }
    guard fd >= 0 else { throw Failure(L("Leitura incompleta.")) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    do {
      return try OriginalIntegrity.read(
        file, url: url, size: size, offset: offset, count: count, sealed: sealed)
    } catch let error as Failure {
      throw Failure(error.message + " " + path)
    }
  }
  func info(_ url: URL) throws -> stat {
    let item = try checkedInfo(url, on: device)
    if hfs { try Self.requireIndependent(item) }
    return item
  }

  static func requireIndependent(_ item: stat) throws {
    guard
      item.st_mode & S_IFMT == S_IFDIR
        || (item.st_mode & S_IFMT == S_IFREG && item.st_nlink == 1)
    else { throw linkedFile }
  }

  private static var linkedFile: Failure {
    Failure(
      L(
        "O caminho contém um link ou arquivo especial. Para enviar, escolha um arquivo comum e independente."
      ), 412)
  }
  nonisolated func checkedInfo(_ url: URL, on device: dev_t?) throws -> stat {
    var s = stat()
    guard lstat(url.path, &s) == 0, s.st_dev == device else { throw invalid }
    return s
  }
  func checkShadow() throws {
    guard liveShadow != nil else { throw invalid }
    do { try liveShadow?.check(shadow) } catch {
      if !drafts.needsReview { try? drafts.register(nil) }
      throw error
    }
  }

  func rootURL() throws -> URL {
    try checkShadow()
    guard let mount else { throw invalid }
    _ = try info(mount)
    if let container {
      let root = mount.appendingPathComponent(container, isDirectory: true)
      guard try info(root).st_mode & S_IFMT == S_IFDIR else { throw invalid }
      return root
    }
    return mount
  }
  func file(_ path: String) throws -> URL {
    let root = try rootURL()
    let names = try pathParts(path)
    guard names.joined(separator: "/") == path, !path.isEmpty else { throw invalid }
    // HFSX permits links. A single-file review or a delayed file event
    // must not turn an intermediate link into a second publication path.
    if hfs {
      let parent = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard parent >= 0 else { throw invalid }
      defer { close(parent) }
      var state = stat()
      guard fstat(parent, &state) == 0, state.st_dev == device else { throw invalid }
      let fd = openat(parent, path, O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
      if fd >= 0 {
        defer { close(fd) }
        guard fstat(fd, &state) == 0, state.st_dev == device else { throw invalid }
        try Self.requireIndependent(state)
      } else if errno == ELOOP {
        throw Self.linkedFile
      } else if errno != ENOENT {
        throw invalid
      }
    }
    return root.appendingPathComponent(path, isDirectory: false)
  }
  func candidate(_ path: String, _ s: stat, url: URL, force: Bool) throws -> Change? {
    try candidate(
      path, s, url: url, force: force, previous: revisions[path], original: originalEntries[path],
      hfs: hfs, exFATDates: exFATDates)
  }
  static func auxiliary(_ name: String) -> Bool {
    [
      ".DS_Store", ".Trashes", ".fseventsd", ".Spotlight-V100", ".TemporaryItems",
      ".DocumentRevisions-V100", ".Trash", ".metadata_never_index", ".VolumeIcon.icns",
      ".com.apple.timemachine.donotpresent",
    ].contains(name) || name.hasPrefix("._")
  }
  static func excluded(_ name: String) -> Bool {
    auxiliary(name) || name.hasPrefix(".~lock.")
  }

  private func reviewTree() throws -> ReviewTree {
    let root = try rootURL()
    guard let device else { throw invalid }
    let tree = ReviewTree(
      root: root, mount: mount, container: container, device: device,
      originalEntries: originalEntries, revisions: revisions, hfs: hfs, exFATDates: exFATDates)
    #if DEBUG
      var instrumented = tree
      instrumented.duringScan = duringScan
      duringScan = nil
      return instrumented
    #else
      return tree
    #endif
  }

  /// This mode requires the complete offline base at mount time, so a
  /// local save does not have to fetch missing original sectors to snapshot.
  /// It never publishes a write, even if the profile changes afterwards.
  @discardableResult package func captureDraft(_ visible: String) async throws -> Bool {
    guard storage.profile.historyOnly, !preparing, !publishing, !comparing, !drafts.needsReview,
      DiskEvents.eligible(visible)
    else { throw invalid }
    guard let path = editPath(visible) else { return false }
    let url = try file(path)
    var info = stat()
    if lstat(url.path, &info) != 0 {
      if errno == ENOENT || errno == ENOTDIR { return false }
      throw invalid
    }
    guard info.st_dev == device else { throw invalid }
    guard info.st_mode & S_IFMT == S_IFREG else { return false }
    publishing = true
    defer { publishing = false }
    let before = try InspectedFile(url)
    let attrs = try MacMetadata.inspect(url).proof(url)
    if let last = recentDrafts[path], last.1 == before.digest, last.2 == attrs {
      let saved = recoveryFolder.appendingPathComponent(last.0.uuidString)
        .appendingPathComponent("local")
      if (try? fileDigest(saved)) == before.digest,
        (try? verifyRetainedMetadata(from: url, to: saved)) != nil
      {
        try before.recheck(url)
        return false
      }
    }
    try reserve(incoming: before.bytes, backup: 0)
    let retained = try await preserve(path, source: url, expected: before.digest)
    try before.recheck(url)
    guard try MacMetadata.inspect(url).proof(url) == attrs else { throw changed }
    try checkShadow()
    if recentDrafts.count >= 512 { recentDrafts.removeAll(keepingCapacity: true) }
    recentDrafts[path] = (retained, before.digest, attrs)
    storage.fileHistory.record(
      .draft, .local, path: path, version: before.digest.base64EncodedString())
    return true
  }

  // Only a direct file event can nominate an upload. Never enumerate the
  // disk or publish old drafts in response to a missing or ambiguous event.
  package func automaticChange(_ visible: String, observed: DraftObservation? = nil) throws -> Change? {
    guard storage.profile.autoUpload == true, DiskEvents.eligible(visible) else { return nil }
    guard !preparing, !publishing, !comparing else { throw invalid }
    guard let path = editPath(visible) else { return nil }
    if let observed { try validate(observed, visible: visible) }
    let url = try file(path)
    var s = stat()
    if lstat(url.path, &s) != 0 {
      if errno == ENOENT || errno == ENOTDIR {
        guard observed?.digest == nil else { throw automaticMismatch(path) }
        return nil
      }
      throw invalid
    }
    guard s.st_dev == device else { throw invalid }
    guard s.st_mode & S_IFMT == S_IFREG, s.st_size > 0,
      var change = try candidate(path, s, url: url, force: true)
    else {
      guard observed?.digest == nil else { throw automaticMismatch(path) }
      return nil
    }
    if let observed {
      guard observed.inode == s.st_ino, observed.stamp == change.stamp, observed.digest != nil
      else { throw automaticMismatch(path) }
    }
    guard change.metadata.isEmpty else {
      throw Failure(
        L("Este arquivo tem atributos que ficam no Mac. Revise antes de enviar.") + " " + path)
    }
    var previous = revisions[path]?.content
    if previous == nil, let old = change.previous {
      let saved = Self.savedFile(archive, path)
      if FileManager.default.fileExists(atPath: saved.path) {
        if s.st_size == old.size {
          previous = try OriginalIntegrity.digest(saved, size: old.size, sealed: sealed)
        }
      } else if !old.versioned && old.size > 0 {
        throw Failure(L("Sem original verificado. Revise o arquivo manualmente.") + " " + path)
      }
    }
    // Reuse the early digest for a changed file. Staging independently
    // hashes every byte before journal.beginUpload. For an unchanged file
    // there will be no stage, so re-read before dropping its queue entry.
    let bytes = try observed?.digest ?? fileDigest(url)
    if observed != nil, bytes == previous, try fileDigest(url) != bytes {
      throw automaticMismatch(path)
    }
    let after = try info(url)
    guard Stamp(after) == change.stamp, after.st_ino == change.inode else { throw changed }
    if let observed { try validate(observed, visible: visible) }
    if bytes == previous { return nil }
    change.reviewedContent = bytes
    change.automatic = true
    change.event = observed?.event ?? drafts.paths[visible]
    return change
  }

  // The menu can list thousands of changes without reading their contents.
  // Before asking for approval, bind just the selected items to their bytes.
  package func bindForReview(_ changes: [Change]) throws -> [Change] {
    guard !publishing, !comparing, !preparing else { throw invalid }
    return try changes.map { change in
      try Task.checkCancellation()
      guard change.session == identity,
        change.previous == (revisions[change.path]?.remote ?? originalEntries[change.path])
      else { throw changed }
      let url = try file(change.path)
      let before = try info(url)
      guard change.stamp == Stamp(before), before.st_ino == change.inode,
        try MacMetadata.inspect(url) == change.metadata
      else { throw changed }
      let attrs = try change.metadata.proof(url)
      let observed = try InspectedFile(url)
      try observed.recheck(url)
      let after = try info(url)
      guard Stamp(after) == change.stamp, after.st_ino == change.inode,
        change.reviewedContent == nil
          || (change.reviewedContent == observed.digest
            && change.reviewedAttributes == attrs),
        try MacMetadata.inspect(url) == change.metadata,
        try change.metadata.proof(url) == attrs
      else { throw mismatch(change.path) }
      var bound = change
      bound.reviewedContent = observed.digest
      bound.reviewedAttributes = attrs
      return bound
    }
  }

  private func mismatch(_ path: String) -> Failure {
    Failure(
      L("Os bytes mudaram após a revisão. Verifique o arquivo antes de enviar.") + " " + path, 412)
  }

  /// Populate the menu without holding this actor for directory I/O. A result
  /// cannot approve a transfer. Selection is still bound to the bytes later.
  package func previewChanges() async throws -> [Change] {
    try Task.checkCancellation()
    guard !publishing, !comparing else { throw invalid }
    let tree = try reviewTree()
    let root = CopyNode(try info(tree.root))
    let generation = reviewGeneration
    let hints = drafts.review
    let changes = try await RecoveryIO.readCopy(on: reviewWorker) {
      try self.collectChanges(tree, force: false, firstOnly: false, hints: hints.paths) { item, _ in
        item
      }
    }
    try Task.checkCancellation()
    guard generation == reviewGeneration, !publishing, !comparing, drafts.isCurrent(hints),
      try rootURL() == tree.root, try CopyNode(info(tree.root)) == root
    else { throw changed }
    return changes
  }

  package func review(
    only path: String? = nil, compareContent: Bool = false, metadataOnly: Bool = false
  ) throws -> [Change] {
    guard !publishing, !comparing else { throw invalid }
    if compareContent {
      try requireOfflineReady()
    }
    if let path {
      guard !path.remoteParts.contains(where: Self.excluded) else {
        throw invalid
      }
      let url = try file(path)
      let choices = try candidate(path, info(url), url: url, force: true).map { [$0] } ?? []
      return metadataOnly ? choices : try bindForReview(choices)
    }
    return try scanChanges(compareContent: compareContent, metadataOnly: metadataOnly)
  }

  // A shortcut cannot ask for permission to leave an edit behind. A save
  // may already be on disk even if its event has not arrived or the user
  // paused automatic uploads. Only inspect metadata, never fetch contents.
  package func hasLocalChanges() throws -> Bool {
    try Task.checkCancellation()
    guard !preparing, !publishing, !comparing else { throw invalid }
    if drafts.needsReview || !drafts.paths.isEmpty { return true }
    return try !scanChanges(compareContent: false, metadataOnly: true, firstOnly: true).isEmpty
  }

  private func scanChanges(compareContent: Bool, metadataOnly: Bool, firstOnly: Bool = false)
    throws -> [Change]
  {
    let tree = try reviewTree()
    let result = try collectChanges(tree, force: compareContent, firstOnly: firstOnly) {
      item, url in
      guard compareContent else { return item }
      var change = item
      let path = change.path
      var before: Data?
      if let old = change.previous, old.size == change.stamp.bytes {
        if let revision = revisions[path] {
          before = revision.content
        } else if old.size == 0 {
          before = Data(SHA256.hash(data: Data()))
        } else {
          before = try OriginalIntegrity.digest(
            Self.savedFile(archive, path), size: old.size, sealed: sealed)
        }
      }
      let current = try fileDigest(url)
      change.reviewedContent = current
      change.reviewedAttributes = try change.metadata.proof(url)
      let after = try info(url)
      guard Stamp(after) == change.stamp, after.st_ino == change.inode else { throw changed }
      if before == current && change.reviewedAttributes == revisions[path]?.attributes {
        return nil
      }
      return change
    }
    return metadataOnly || compareContent ? result : try bindForReview(result)
  }
}

extension EditSession {
  func stage(_ change: Change, url: URL, journal: Journal, progress: UploadReporter?) throws
    -> SHA256.Digest
  {
    let digest = try withSharedReadLock(at: url.path) { fd in
      let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      var s = stat()
      guard fstat(fd, &s) == 0, s.st_dev == device, (s.st_mode & S_IFMT) == S_IFREG,
        s.st_ino == change.inode, Stamp(s) == change.stamp
      else { throw changed }
      if hfs { try Self.requireIndependent(s) }
      let output = try JournalWriter(journal, progress: progress?.step(.saving))
      var hash = SHA256()
      var received: Int64 = 0
      while let part = try input.readChunk(upToCount: 1 << 20), !part.isEmpty {
        try Task.checkCancellation()
        received += Int64(part.count)
        guard received <= change.bytes else { throw changed }
        try output.write(contentsOf: part)
        hash.update(data: part)
      }
      try output.finish()
      let after = try info(url)
      guard received == change.bytes, after.st_ino == s.st_ino, Stamp(after) == change.stamp else {
        throw changed
      }
      return hash.finalize()
    }
    guard let digest else { throw invalid }
    return digest
  }
  private func prepare(_ change: Change, session: UInt64) async throws {
    let path = change.path
    storage.refresh()
    if let old = change.previous {
      guard try await storage.stat(path) == old else { throw changed }
      if let confirmed = revisions[path], !old.versioned {
        // List timestamps on FTP and SFTP can be rounded to the minute.
        guard try await Data(storage.verifyUpload(path, entry: old)) == confirmed.content else {
          throw changed
        }
      }
      if originalEntries[path] != nil {
        let saved = Self.savedFile(archive, path)
        if !FileManager.default.fileExists(atPath: saved.path) {
          guard originalEntries[path] == old else { throw changed }
          let temporary = archive.appendingPathComponent(UUID().uuidString)
          defer { try? FileManager.default.removeItem(at: temporary) }
          guard
            let hash = try await storage.download(
              path, to: temporary, control: DownloadControl(), batchEntry: nil,
              captureOriginalHash: true, progress: { _, _ in })
          else { throw invalid }
          storage.refresh()
          guard try await storage.stat(path) == old else { throw changed }
          try OriginalIntegrity.install(temporary, as: saved, size: old.size, expected: hash)
        } else if let initial = originalEntries[path] {
          let original = try OriginalIntegrity.digest(saved, size: initial.size, sealed: sealed)
          if revisions[path] == nil && !old.versioned {
            guard try await Data(storage.verifyUpload(path, entry: old)) == original else {
              throw changed
            }
          }
        }
      }
    } else {
      var parent = ""
      for name in try pathParts(path).dropLast() {
        let next = parent.appendingRemote(name)
        if let existing = try await storage.list(parent).first(where: { $0.name == name }) {
          guard existing.directory else { throw changed }
        } else {
          try await storage.apply(.mkdir, to: next, session: session)
        }
        parent = next
      }
    }
  }
  /// Explicit, individually confirmed publications. A rename creates a new
  /// remote path. No local deletion generates a remote delete.
  package func publish(
    _ change: Change, progress: UploadReporter? = nil, session: UInt64? = nil
  ) async throws {
    guard !publishing, !preparing, !comparing, change.session == identity,
      change.previous == (revisions[change.path]?.remote ?? originalEntries[change.path])
    else { throw changed }
    publishing = true
    defer { publishing = false }
    try await commit(change, replacing: nil, progress: progress, session: session)
  }
  func visiblePath(_ path: String) -> String { container.map { $0.appendingRemote(path) } ?? path }

  // A local disk may return decomposed names. Use the reviewed remote
  // spelling of each existing component without going online to stage a file.
  func journalDestination(_ change: Change) throws -> String {
    var result = ""
    let parts = try pathParts(change.path)
    for (i, component) in parts.enumerated() {
      let key = result.appendingRemote(component)
      let known = i == parts.count - 1 ? change.previous : originalEntries[key]
      result = result.appendingRemote(
        known?.name ?? component.precomposedStringWithCanonicalMapping)
    }
    return result
  }

  func commit(
    _ change: Change, replacing reviewed: Proposal?, progress: UploadReporter?,
    session: UInt64? = nil
  ) async throws {
    let token = session ?? storage.sessionGeneration
    try storage.checkSession(token)
    let visible = visiblePath(change.path)
    let event = drafts.paths[visible]
    guard let reviewedBytes = change.reviewedContent else { throw changed }
    if change.automatic {
      guard !drafts.needsReview, event == change.event else { throw changed }
      guard try !Journal.hasPending(storage.profile.id, base: journals) else {
        throw Failure(L("Resolva as pendências antes de retomar."), 412)
      }
    }
    let url = try file(change.path)
    guard Stamp(try info(url)) == change.stamp,
      try MacMetadata.inspect(url) == change.metadata,
      try change.metadata.proof(url) == change.reviewedAttributes
    else { throw changed }
    let journal = try Journal(
      profile: storage.profile, path: journalDestination(change), size: change.bytes,
      version: change.previous?.etag ?? "", base: journals)
    let expected = try stage(change, url: url, journal: journal, progress: progress)
    // A mismatched stage is salvageable, never eligible for automatic
    // recovery or publication under another name without an explicit review.
    guard reviewedBytes == Data(expected) else {
      throw change.automatic ? automaticMismatch(change.path) : mismatch(change.path)
    }
    try journal.beginUpload(Data(expected))
    do {
      if let reviewed, reviewed.remote != nil {
        try await verifyRemote(reviewed)
      } else {
        try await prepare(change, session: token)
      }
      let recovery = try await retainVersion(
        change, staged: change.metadata.isEmpty ? journal.file : url, digest: Data(expected),
        priorSaved: reviewed?.difference == .conflict)
      try checkShadow()
      // A writer may preserve both timestamp and length while the snapshot
      // is being staged. Reject a mixed snapshot even on coarse exFAT clocks.
      guard try fileDigest(url, feedback: progress?.step(.checkingSource)) == Data(expected) else {
        throw change.automatic ? automaticMismatch(change.path) : mismatch(change.path)
      }
      if change.automatic && (drafts.needsReview || drafts.paths[visible] != event) {
        throw changed
      }
      let check = try info(url)
      guard check.st_ino == change.inode, Stamp(check) == change.stamp,
        try MacMetadata.inspect(url) == change.metadata,
        try change.metadata.proof(url) == change.reviewedAttributes
      else { throw changed }
      var prior: Data?
      if let previous = change.previous {
        if !previous.versioned {
          prior = try reviewed?.remoteHash ?? baseline(change.path)
          guard prior != nil else { throw changed }
        } else if storage.profile.kind == .dav {
          // A server can reuse even a quoted DAV ETag. Compare against
          // the verified prior bytes retained for this edit. A fresh GET
          // here could silently adopt a different writer's revision.
          prior = reviewed?.remoteHash ?? recovery.previous
          guard prior != nil else { throw changed }
        }
      }
      guard
        let result = try await storage.apply(
          .put(journal.file, change.previous), to: change.path,
          expected: Data(expected), baseline: prior, session: token, journal: journal,
          progress: progress)
      else { throw changed }
      var updated = revisions
      updated[change.path] = Revision(
        local: change.stamp, remote: result, content: Data(expected), retained: recovery.retained,
        attributes: change.reviewedAttributes)
      try DiskState.write(updated, to: ledger)
      revisions = updated
    } catch let signal as EditorSignal {
      // This is only raised before moving the original. A lost reply or
      // a rollback still needs the usual unconfirmed-publication review.
      try? journal.record("editing")
      throw signal.conflict
    } catch {
      try? journal.recordFailure(error)
      throw error
    }
    try journal.confirmed()
    try drafts.confirmed(visible, event: event)
  }
}

func fileDigest(_ url: URL, feedback: UploadReporter.Step? = nil) throws -> Data {
  try fileDigest(url, feedback: feedback, accepting: { _ in true })
}

func fileDigest(
  _ url: URL, noLinks: Bool = false, progress: (@Sendable (Double) -> Void)? = nil,
  feedback: UploadReporter.Step? = nil,
  accepting: (stat) throws -> Bool
) throws -> Data {
  let links = noLinks ? O_NOFOLLOW_ANY : O_NOFOLLOW
  let fd = Darwin.open(url.path, O_RDONLY | links | O_NONBLOCK | O_CLOEXEC)
  guard fd >= 0 else { throw Failure(L("Leitura incompleta.")) }
  defer { close(fd) }
  return try fileDigest(
    descriptor: fd, progress: progress, feedback: feedback, accepting: accepting)
}

func fileDigest(
  descriptor fd: Int32, progress: (@Sendable (Double) -> Void)? = nil,
  feedback: UploadReporter.Step? = nil,
  observing: ((UnsafeRawBufferPointer) -> Void)? = nil,
  accepting: (stat) throws -> Bool
) throws -> Data {
  var hash = SHA256()
  try readStableBytes(descriptor: fd, progress: progress, feedback: feedback, accepting: accepting) {
    hash.update(bufferPointer: $0)
    observing?($0)
  }
  return Data(hash.finalize())
}

/// Share the same bounded, cancellation-aware scan across digest formats.
func readStableBytes(
  descriptor fd: Int32, progress: (@Sendable (Double) -> Void)? = nil,
  feedback: UploadReporter.Step? = nil, accepting: (stat) throws -> Bool,
  consume: (UnsafeRawBufferPointer) throws -> Void
) throws {
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, try accepting(info) else {
    throw Failure(L("Leitura incompleta."))
  }
  // A single bounded buffer even on long synchronous scans outside a run loop.
  let buffer = UnsafeMutableRawBufferPointer.allocate(
    byteCount: min(1 << 20, max(1, Int(info.st_size))), alignment: 64)
  defer { buffer.deallocate() }
  // Never chase an appending writer. Bound the work by the original
  // size and reject a short or changing file, even on a coarse clock.
  var remaining = info.st_size
  feedback?.update(0, of: info.st_size)
  var last: ContinuousClock.Instant? = progress != nil || feedback != nil ? .now : nil
  while remaining > 0 {
    try Task.checkCancellation()
    // A retained descriptor may also serve a preview or a later comparison.
    // Always hash from zero, leaving the caller's position unchanged.
    let n = Darwin.pread(
      fd, buffer.baseAddress, min(buffer.count, Int(remaining)), info.st_size - remaining)
    if n < 0 && errno == EINTR { continue }
    guard n > 0 else { throw Failure(L("Leitura incompleta.")) }
    let bytes = UnsafeRawBufferPointer(rebasing: buffer[..<n])
    try consume(bytes)
    remaining -= Int64(n)
    if let previous = last, previous.duration(to: .now) >= .milliseconds(250) {
      last = .now
      progress?(Double(info.st_size - remaining) / Double(info.st_size))
      feedback?.update(info.st_size - remaining, of: info.st_size)
    }
  }
  var after = stat()
  guard remaining == 0, fstat(fd, &after) == 0,
    EditSession.Stamp(after) == EditSession.Stamp(info), try accepting(after)
  else { throw Failure(L("Leitura incompleta.")) }
  try Task.checkCancellation()
}

extension EditSession {
  package struct OfflinePlan: Sendable {
    package let count: Int
    package let bytes: Int64
    package let available: Int64?
    package var storedCount: Int = 0
    package var storedBytes: Int64 = 0
    package var ready: Bool { count == 0 }
    package var fits: Bool {
      ready || (try? EditSession.requireFreeSpace(available, incoming: bytes, backup: 0)) != nil
    }
  }

  var offlineInventory: OfflineInventory {
    OfflineInventory(
      originals: originalEntries, directories: originalDirectories,
      revisions: revisions, archive: archive)
  }

  private func missingOriginals() throws -> [String] {
    try offlineInventory.missing()
  }

  private func plan(for paths: [String]) throws -> OfflinePlan {
    let capacity = try archive.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity
    var bytes: Int64 = 0
    for path in paths {
      try Task.checkCancellation()
      guard let entry = originalEntries[path], entry.size >= 0, entry.size <= Int64.max - bytes
      else { throw invalid }
      bytes += entry.size
    }
    return OfflinePlan(count: paths.count, bytes: bytes, available: capacity.map(Int64.init))
  }

  /// Comparison needs this guard in the same actor turn as its reservation.
  func requireOfflineReady() throws {
    _ = try rootURL()
    guard try offlineInventory.estimate(selection: nil).ready else {
      throw Failure(L("Prepare o disco para uso offline primeiro."))
    }
  }

  private func inspectOffline<T: Sendable>(
    control: DownloadControl? = nil, readingFiles: Bool = false,
    _ body: @escaping @Sendable (OfflineInventory) throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    guard !preparing else { throw invalid }
    let root = try rootURL()
    let anchor = CopyNode(try info(root))
    let generation = reviewGeneration
    let snapshot = offlineInventory
    let profile = storage.profile.id
    let value = try await DownloadControl.interruptibleRead(control) {
      if readingFiles {
        return try await RecoveryIO.perform(for: profile) { try body(snapshot) }
      }
      return try await RecoveryIO.read(for: profile) { try body(snapshot) }
    }
    try Task.checkCancellation()
    guard generation == reviewGeneration, try rootURL() == root,
      try CopyNode(info(root)) == anchor
    else { throw changed }
    return value
  }

  package func offlinePlan(selection: Set<String>? = nil) async throws -> OfflinePlan {
    try await inspectOffline { try $0.estimate(selection: selection) }
  }

  package struct OfflineAudit: Sendable, Equatable {
    package let files: Int
    package let bytes: Int64
  }

  /// A read-only, point-in-time audit. Never use it as permission to upload
  /// or remove a draft. Sector reads continue checking their own blocks.
  package func auditOffline(
    selection: Set<String>?, plan: OfflinePlan,
    progress: @escaping @Sendable (OfflineAudit) -> Void = { _ in }
  ) async throws -> OfflineAudit {
    try await inspectOffline(readingFiles: true) {
      try $0.audit(selection: selection, plan: plan, progress: progress)
    }
  }

  /// Take a value snapshot. A transfer need not wait for the report,
  /// but a new receipt or a remount invalidates any outstanding result.
  package func checkOfflineVersions(
    selection: Set<String>, progress: @Sendable (Int) async -> Void = { _ in }
  ) async throws -> OfflineVersionReport {
    try await offlineReport(selection, estimate: nil, reading: { _ in }, progress: progress)
  }

  /// Metadata only unless the user explicitly opted in to downloading this exact list.
  /// Do not fall back to Finder's connection or broaden the scope to the disk.
  package func checkSavedVersions(
    _ reference: OfflineSelectionReference, generation token: UInt64,
    download: ListDownload = .none,
    starting: @Sendable (Int, Int64) async throws -> Void = { _, _ in }
  ) async throws -> (item: SavedOfflineSelection, summary: OfflineVersionReport.Summary)?
  {
    try Task.checkCancellation()
    try storage.checkReadSession(token)
    guard storage.permitsOfflineCheck, !publishing, !comparing, !preparing else { return nil }
    let (item, paths) = try await openOfflineSelection(reference)
    try storage.checkReadSession(token)
    let root = try rootURL()
    let generation = reviewGeneration
    let reader = storage.offlineReader(session: token)
    guard reader.lane != nil, !publishing, !comparing, !preparing else { return nil }
    let list: @Sendable (String) async throws -> [Entry] = { [storage] path in
      guard storage.permitsOfflineCheck else { throw CancellationError() }
      return try await reader.list(path)
    }
    let assessment = try await OfflineVersionReport.assess(
      originals: originalEntries, receipts: revisions, selection: paths,
      kind: storage.profile.kind, receiveChanges: download == .incoming, list: list)
    try Task.checkCancellation()
    try storage.checkReadSession(token)
    try await requireCurrentSelection(item)
    guard !publishing, !comparing, generation == reviewGeneration, try rootURL() == root
    else { throw changed }
    try storage.checkReadSession(token)
    var summary = assessment.summary
    guard download != .none else { return (item, summary) }
    guard storage.profile.kind.web, sealed, let anchor = selectionAnchor
    else {
      summary.preparation = .review
      return (item, summary)
    }

    // No preparation lock while waiting on the network. A foreground
    // operation wins and invalidates this plan, including same-count edits.
    let mounted = try CopyNode(info(root))
    func checkpoint() throws {
      try Task.checkCancellation()
      try storage.checkReadSession(token)
      guard storage.permitsOfflineCheck, !publishing, !comparing, !preparing,
        reviewGeneration == generation, try rootURL() == root, try CopyNode(info(root)) == mounted
      else { throw CancellationError() }
    }
    let plan: OfflinePreload
    if download == .incoming {
      if try OfflineInbox.occupied(in: directory, anchor: anchor) {
        summary.preparation = .waitingForReview
        return (item, summary)
      }
      guard let incoming = assessment.incoming, incoming.skip == nil, summary.uncertain == 0,
        summary.differences == incoming.items.count
      else {
        summary.preparation = assessment.incoming?.skip ?? .review
        return (item, summary)
      }
      guard !incoming.items.isEmpty else {
        summary.preparation = .unchanged
        return (item, summary)
      }
      guard incoming.bytes <= OfflineInbox.capacity else {
        summary.preparation = .overLimit
        return (item, summary)
      }
      plan = incoming
    } else {
      guard summary.differences == 0, summary.uncertain == 0 else {
        summary.preparation = .review
        return (item, summary)
      }
      plan = try await inspectOffline { try $0.preload(selection: paths) }
    }
    try checkpoint()
    let capacity = try archive.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity
    if let skip = plan.decision(available: capacity.map(Int64.init)) {
      summary.preparation = skip
      return (item, summary)
    }
    try await starting(plan.items.count, download == .incoming ? 2 * plan.bytes : plan.bytes)
    try await requireCurrentSelection(item)
    try checkpoint()
    let workspace = try OfflinePreload.Workspace(
      folder: listStaging, archive: archive, anchor: anchor)
    var staged = [OfflinePreload.Staged]()
    var batch: OfflineInbox.Pending?
    defer { workspace.discard(staged, manifest: batch?.manifest) }
    for file in plan.items {
      try checkpoint()
      try workspace.validate()
      staged.append(
        try await reader.stage(file, in: workspace.folder, confirm: download == .incoming))
    }
    try checkpoint()
    if download == .incoming {
      let profile = storage.profile
      batch = try await RecoveryIO.read(for: profile.id) { [staged] in
        try OfflineInbox.prepare(
          in: workspace, profile: profile, anchor: anchor, item: item,
          plan: plan, files: staged)
      }
      try checkpoint()
      // A selected parent may have been renamed, or gained a new child
      // after the first listing. Reassess the exact saved selection.
      let latest = try await OfflineVersionReport.assess(
        originals: originalEntries, receipts: revisions, selection: paths,
        kind: profile.kind, receiveChanges: true, list: list)
      try plan.requireSameChanges(latest.incoming)
      guard latest.summary.matching == summary.matching,
        latest.summary.folders == summary.folders,
        latest.summary.differences == summary.differences, latest.summary.uncertain == 0
      else { throw changed }
      summary = latest.summary
    } else {
      try await plan.verify(list: list)
    }
    try await requireCurrentSelection(item)
    try checkpoint()
    // No suspension between validating the list and publishing the sealed
    // files. Each installation is exclusive, even when a late operation fails.
    if let batch {
      try batch.publish {
        try Task.checkCancellation()
        try storage.checkReadSession(token)
      }
      summary.preparation = .received(files: staged.count, bytes: plan.bytes)
      return (item, summary)
    }
    defer { reviewGeneration &+= 1 }
    try workspace.publish(staged) {
      try Task.checkCancellation()
      try storage.checkReadSession(token)
    }
    summary.preparation = .prepared(files: staged.count, bytes: plan.bytes)
    return (item, summary)
  }

  package func checkOfflineContents(
    selection: Set<String>, estimate: Int64,
    reading: @escaping @Sendable (OfflineVersionReport.Reading) -> Void = { _ in }
  ) async throws -> OfflineVersionReport {
    try await offlineReport(selection, estimate: estimate, reading: reading, progress: { _ in })
  }

  private func offlineReport(
    _ selection: Set<String>, estimate: Int64?,
    reading: @escaping @Sendable (OfflineVersionReport.Reading) -> Void,
    progress: @Sendable (Int) async -> Void
  ) async throws -> OfflineVersionReport {
    try Task.checkCancellation()
    let root = try rootURL()
    let source = storage.currentSession
    let token = source.generation
    let generation = reviewGeneration
    let reader = storage.offlineReader(session: token)
    let contents: OfflineContentCheck?
    if let estimate {
      contents = OfflineContentCheck(
        archive: archive, sealed: sealed, estimate: estimate,
        read: { path, entry, observe in
          try await reader.digest(path, entry: entry, observe: observe)
        }, progress: reading)
    } else {
      contents = nil
    }
    let report = try await OfflineVersionReport.run(
      originals: originalEntries, receipts: revisions, selection: selection,
      kind: storage.profile.kind, contents: contents, origin: source,
      list: { try await reader.list($0) },
      progress: progress)
    try Task.checkCancellation()
    try storage.checkReadSession(token)
    guard generation == reviewGeneration, try rootURL() == root else { throw changed }
    return report
  }

  package func prepareOffline(
    selection: Set<String>? = nil, control: DownloadControl,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let token = storage.sessionGeneration
    let paths: [String]
    while true {
      try await control.checkpoint()
      do {
        paths = try await inspectOffline(control: control) {
          try $0.orderedMissing(selection: selection, control: control)
        }
        break
      } catch is DownloadPaused {
        // A resumed preparation must use the latest receipts and originals.
        continue
      }
    }
    try await materialize(paths, session: token, control: control, progress: progress)
  }

  private func materialize(
    _ paths: [String], session token: UInt64, control: DownloadControl,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    guard !preparing, !publishing, !comparing else { throw invalid }
    preparing = true
    defer { preparing = false }
    try await control.checkpoint()
    let estimate = try plan(for: paths)
    guard estimate.fits else { throw Failure(L("Espaço insuficiente no Mac."), 507) }
    guard !estimate.ready else { return }
    try storage.checkReadSession(token)
    let fm = FileManager.default
    try fm.createDirectory(
      at: staging, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: staging) }
    var done: Int64 = 0
    var last = ContinuousClock.now
    await progress(0, estimate.bytes)
    var start = 0
    while start < paths.count {
      try await control.checkpoint()
      try storage.checkReadSession(token)
      if mount != nil { _ = try rootURL() }
      // Bound the retry cost, amortize directory listings on small files,
      // and keep the volume queue available to Finder between transfers.
      let folder = parent(paths[start])
      var end = start
      var size: Int64 = 0
      while end < paths.count && end - start < 64 && parent(paths[end]) == folder {
        let n = originalEntries[paths[end]]!.size
        if end > start && size + n > 2 << 20 { break }
        size += n
        end += 1
      }
      let batch = paths[start..<end]
      var received = [String: Data]()
      storage.refresh()
      for path in batch {
        try await control.checkpoint()
        let entry = originalEntries[path]!
        let offset = done
        do {
          received[path] = try await storage.download(
            path, to: Self.savedFile(staging, path), control: control,
            batchEntry: entry, captureOriginalHash: true, session: token
          ) { value, total in
            if total > 1 << 20 && value > 0 && offset + value < estimate.bytes {
              await progress(offset + value, estimate.bytes)
            }
          }
        } catch is CancellationError { throw CancellationError() } catch {
          try storage.checkReadSession(token)
          throw Failure(path + " · " + error.localizedDescription)
        }
        done += entry.size
      }
      try await control.checkpoint()
      try storage.checkReadSession(token)
      if mount != nil { _ = try rootURL() }
      // No original becomes visible based on a check started before
      // a pause. Only the current bounded batch needs to be rechecked.
      verification: while true {
        try await control.checkpoint()
        let sequence = control.pauseSequence
        storage.refresh()
        for path in batch {
          guard try control.ready(since: sequence) else { continue verification }
          guard let entry = originalEntries[path],
            try await storage.stat(path, session: token) == entry
          else {
            throw Failure(L("Arquivo modificado durante a cópia.") + " " + path, 412)
          }
        }
        for path in batch {
          guard try control.ready(since: sequence) else { continue verification }
          if let entry = originalEntries[path], !entry.versioned {
            do {
              let verified = try await storage.readCopySourceOnce(
                path, entry: entry, session: token, control: control)
              guard verified == received[path] else { throw changed }
            } catch is DownloadPaused {
              continue verification
            }
          }
        }
        if try control.ready(since: sequence) { break }
      }
      try storage.checkReadSession(token)
      if mount != nil { _ = try rootURL() }
      let installer = try OriginalIntegrity.Installer(from: staging, to: archive)
      for path in batch {
        guard let hash = received[path], let entry = originalEntries[path] else { throw invalid }
        let name = Self.savedName(path)
        try installer.install(name, as: name, size: entry.size, expected: hash)
      }
      start = end
      if start == batch.count || last.duration(to: .now) >= .milliseconds(200)
        || start == paths.count
      {
        await progress(done, estimate.bytes)
        try Task.checkCancellation()
        try storage.checkReadSession(token)
        last = .now
      }
    }
  }
}
