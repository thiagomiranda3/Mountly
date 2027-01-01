import AppKit
import Combine
import FSKit
import Foundation
import MountCore
import SwiftUI
import UserNotifications

struct Summary: Identifiable, Codable, Equatable, Sendable {
  let id: UUID, name: String, kind: Provider, auto: Bool, readOnly: Bool
  let conditional: Bool?
  let namedWiFi: Bool?
  let vpnRequired: Bool?
  let localDisk: Bool?
  let editingDisk: Bool?
  let editCapacity: EditCapacity?
  // The target can change without a change in name or menu flags.
  let revision: UUID?
  enum CodingKeys: String, CodingKey, CaseIterable {
    case id, name, kind, auto, readOnly, conditional, namedWiFi, vpnRequired, localDisk,
      editingDisk,
      editCapacity, revision
  }
  func matches(_ profile: Profile) -> Bool {
    guard id == profile.id, kind == profile.kind, revision == profile.catalogRevision else {
      return false
    }
    // Profiles from before the revision field may lack optional display flags.
    return revision == nil ? name == profile.name : self == Summary(profile)
  }
  init(_ p: Profile) {
    revision = p.catalogRevision
    editCapacity = p.editCapacity
    conditional = p.conditionalMount
    namedWiFi = p.wifiRequired
    vpnRequired = p.networkRule == .vpn
    // Older saved summaries describe the requested mode. Keep their
    // exact comparison so an owner can open the editor and review FTP
    // access. An unconfirmed profile cannot be mounted for writing.
    localDisk = p.usesLocalDisk
    editingDisk = p.requestsEditingDisk
    id = p.id
    name = p.name
    kind = p.kind
    auto = p.auto
    readOnly = !p.requestsWriteAccess
  }
}

@MainActor final class Manager: ObservableObject {
  let updates = Updates()
  let indicators = FinderIndicators()
  var shareChecks = [UUID: ShareCheck]()
  private(set) var profileList: ProfileList
  static var profileFolder: URL {
    Journal.root.deletingLastPathComponent().appendingPathComponent(
      "Connections.noindex", isDirectory: true)
  }
  @Published private(set) var profileIssue: String?
  @Published private(set) var profiles: [Summary] = []
  private(set) var mountInstances = [UUID: UUID]()
  var filePanels = [UUID: any MountFilePanel]()
  @Published private(set) var mounts: [UUID: URL] = [:] {
    didSet {
      for id in oldValue.keys where oldValue[id] != mounts[id] {
        if let instance = mountInstances.removeValue(forKey: id) {
          copyWindows.mountEnded(id, mount: instance)
        }
        filePanels.removeValue(forKey: id)?.cancelPanel()
      }
      for (id, point) in mounts where oldValue[id] != point { mountInstances[id] = UUID() }
      indicators.sync(self)
    }
  }
  @Published var automaticStatus = [UUID: UploadStatus]()
  var automatic = [UUID: AutomaticUploads]()
  private(set) var favoriteKeys = [UUID: String]()
  @Published var working: [UUID: String] = [:] {
    didSet {
      prioritizeForeground(working)
      for id in oldValue.keys where working[id] == nil {
        automatic[id]?.schedule()
        indicators.changed(id)
      }
    }
  }
  @Published private(set) var issues: [UUID: String] = [:]
  @Published private(set) var saveWarnings = [UUID: FinderSaveWarnings]()
  @Published private(set) var transfers: [UUID: String] = [:] {
    didSet { prioritizeForeground(transfers) }
  }
  @Published var alert: String?
  @Published private(set) var pending: [UUID: Int] = [:]
  private var pendingGenerations = [UUID: UInt64]()
  private lazy var pendingCounts = PendingCounts { [weak self] values in
    self?.applyPending(values)
  }
  var queueInspection: (ticket: UUID, task: Task<Void, Never>)?
  #if DEBUG
    var queuedCopyStarted: ((UUID, DownloadControl) -> Void)?
    var beforeEject: (@MainActor (UUID) async throws -> Void)?

    // Exercise the normal mount-change observer without attaching a disk.
    func previewCopyMount(_ id: UUID, at point: URL?) {
      precondition(CommandLine.arguments.contains("--smoke-test"))
      precondition(bridges[id] == nil && !profiles.contains { $0.id == id })
      mounts[id] = point
    }
  #endif
  @Published var copyQueue = CopyQueue() {
    didSet { queueSelectionChanged() }
  }
  @Published var secondaryCopies: [UUID: CopyJob] = [:] {
    didSet {
      prioritizeForeground(secondaryCopies)
      indicators.copiesChanged(oldValue, secondaryCopies)
    }
  }
  @Published var copies: [UUID: CopyJob] = [:] {
    didSet {
      prioritizeForeground(copies)
      indicators.copiesChanged(oldValue, copies)
      for id in oldValue.keys where copies[id] == nil { automatic[id]?.schedule() }
    }
  }
  @Published var reports = [UUID: ServerReport]() {
    didSet { indicators.changed() }
  }
  var serverJobs = [UUID: Task<Void, Never>]()
  @Published var listChecks = [UUID: ListCheckStatus]()
  var listCheckJobs = [UUID: Task<Void, Never>]()
  struct RecoveryJob {
    let task: Task<Void, Never>
    let requiresMount: Bool
    var isCancelled: Bool { task.isCancelled }
  }
  @Published private(set) var recoveryJobs = [UUID: RecoveryJob]()

  /// The menu can be dismissed or switch sections while a chooser is open.
  /// Keep the cancel action with its connection until cleanup has finished.
  @discardableResult
  func runRecovery(
    _ id: UUID, requiresMount: Bool = true, failure: (@MainActor (String) -> Void)? = nil,
    operation: @escaping @MainActor () async throws -> Void
  ) -> Task<Void, Never>? {
    guard recoveryJobs[id] == nil else {
      filePanels[id]?.focusPanel()
      return nil
    }
    guard canReviewPending(id) else { return nil }
    let task = Task {
      defer { recoveryJobs[id] = nil }
      do {
        try Task.checkCancellation()
        try await operation()
      } catch is CancellationError {
      } catch {
        if let failure {
          failure(error.localizedDescription)
        } else {
          alert = error.localizedDescription
        }
      }
    }
    recoveryJobs[id] = RecoveryJob(task: task, requiresMount: requiresMount)
    return task
  }

  func cancelRecovery(_ id: UUID) {
    guard let job = recoveryJobs[id], !job.isCancelled else { return }
    objectWillChange.send()
    job.task.cancel()
  }
  @Published var history: [ActivityItem] = []
  @Published private(set) var indexing = Set<UUID>()
  private var mountJobs = [UUID: Task<Void, Never>]()
  func cancelIndexing(_ id: UUID) {
    if indexing.contains(id) {
      mountJobs[id]?.cancel()
      working[id] = L("Cancelando…")
    }
  }
  private(set) var uploads: [UUID: [UUID: UploadProgress]] = [:]
  private(set) var bridges: [UUID: Bridge] = [:]
  @Published private(set) var readIssues = [UUID: [ReadActivity.Interruption]]()
  private var readObservers = [UUID: AnyCancellable]()

  // Most reads are speculative or invisible to the user. Only a failure
  // or its dismissal should update the menu bar, never normal progress.
  private func observeReadIssues(_ id: UUID, bridge: Bridge) {
    let events = bridge.storage.readActivity.warningEvents()
    let initial = bridge.storage.readActivity.interruptions
    if !initial.isEmpty { readIssues[id] = initial }
    let watcher = Task { @MainActor [weak self, weak bridge] in
      for await _ in events {
        guard !Task.isCancelled, let self, let bridge, self.bridges[id] === bridge else { return }
        let current = bridge.storage.readActivity.interruptions
        let displayed = self.readIssues[id] ?? []
        if !current.elementsEqual(displayed, by: { $0.id == $1.id }) {
          self.readIssues[id] = current.isEmpty ? nil : current
        }
      }
    }
    readObservers[id] = AnyCancellable { watcher.cancel() }
  }

  @Published private(set) var unconfirmed: [UUID: Mount.Unconfirmed] = [:]
  @Published private(set) var checkingEjections = Set<UUID>()
  var wifi: WiFiMonitor?
  var vpn: VPNMonitor?
  #if DEBUG
    var simulatedNetwork: NetworkConditions?
  #endif
  var ruleEvaluation: Task<Void, Never>?
  var matchingNetworks = Set<UUID>()
  @Published var networkDecisions = [UUID: RuleNotice]()
  // The trigger at attachment time, never a claim about the current route.
  private(set) var automaticTriggers = [UUID: String]()
  var sessionEvents: SessionEvents?
  var openingSessions = [UUID: OpeningSession]()
  private var observer: AnyCancellable?
  private var cacheArrival: AnyCancellable?
  @Published private(set) var cacheFolder = CacheFolder.read()
  private(set) var settings: NSWindow?
  var transferPreview: TransferPreviewWindow?
  var cloudWindow: CloudLoginWindow?
  let copyWindows = CloudCopyWindows()
  static var signedExtension: Bool {
    Bundle.main.object(forInfoDictionaryKey: "MountlyKeychainGroup") != nil
  }
  static let defaults: UserDefaults = {
    #if DEBUG || MOUNTLY_BENCH
      if CommandLine.arguments.contains("--smoke-test") {
        return UserDefaults(suiteName: "Mountly.Test." + UUID().uuidString)!
      }
    #endif
    return .standard
  }()
  @Published private(set) var profileRecovery: Task<Void, Never>?
  @Published private(set) var vaultOperation: UUID?

  func beginVaultOperation() -> UUID? {
    guard vaultOperation == nil, !updates.staging else { return nil }
    let token = UUID()
    vaultOperation = token
    return token
  }

  func finishVaultOperation(_ token: UUID) {
    if vaultOperation == token { vaultOperation = nil }
  }

  var busy: Bool {
    vaultOperation != nil || profileRecovery != nil || volumeWork || cloudWindow?.working == true
      || copyWindows.working
  }

  private var volumeWork: Bool {
    !working.isEmpty || !unconfirmed.isEmpty || !transfers.isEmpty || !copies.isEmpty
      || !secondaryCopies.isEmpty
      || copyQueue.next != nil || !recoveryJobs.isEmpty
  }
  init() {
    Self.defaults.register(defaults: [
      "idle": 30, "cache": 0, "reserveGiB": 1, "ttl": 15, "rate": 0, "fskit": true,
    ])
    profileList = ProfileList(defaults: Self.defaults, folder: Self.profileFolder)
    profiles = profileList.summaries
    profileIssue = profileList.error
    observer = NSWorkspace.shared.notificationCenter.publisher(
      for: NSWorkspace.didUnmountNotification
    ).sink { [weak self] notification in
      guard let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else {
        return
      }
      Task { @MainActor in await self?.receivedUnmount(url) }
    }
    configureCache(Self.defaults.integer(forKey: "diskMiB"))
    refreshPending()
    configureWiFi()
    for p in profiles where p.auto && p.conditional != true { mount(p, interactive: false) }
  }
  private(set) var unavailableJournals = Set<UUID>()
  func pendingGeneration(_ id: UUID) -> UInt64 { pendingGenerations[id, default: 0] }
  var menuNeedsAttention: Bool {
    profileIssue != nil || !issues.isEmpty || !readIssues.isEmpty || !saveWarnings.isEmpty
      || !unavailableJournals.isEmpty
      || pending.values.contains { $0 > 0 }
      || automaticStatus.values.contains {
        if case .paused(.some) = $0 { return true }
        return false
      }
  }

  func pendingCount(_ id: UUID) -> Int? {
    if let count = pending[id] { return count }
    return unavailableJournals.contains(id) || pendingCounts.isLoading(id) ? nil : 0
  }

  // This is a display cache only. Never use these counts to authorize
  // changing a profile, ejecting a volume or sending another file.
  func refreshPending(_ id: UUID? = nil) {
    if let id {
      guard profiles.contains(where: { $0.id == id }) else { return }
      pendingCounts.request([id])
    } else {
      pendingCounts.request(Set(profiles.map(\.id)))
    }
  }
  func waitForPending() async { await pendingCounts.wait() }

  func applyPending(_ values: [PendingCounts.Total]) {
    var next = pending
    for item in values {
      pendingGenerations[item.id, default: 0] &+= 1
      if item.count == nil {
        unavailableJournals.insert(item.id)
      } else {
        unavailableJournals.remove(item.id)
      }
      next[item.id] = item.count
    }
    pending = next
    indicators.pendingChanged(values.map(\.id))
  }

  private func prunePending() {
    let retained = Set(profiles.map(\.id))
    pendingCounts.retain(retained)
    let obsolete = pendingGenerations.keys.filter { !retained.contains($0) }
    guard !obsolete.isEmpty else { return }
    for id in obsolete { pendingGenerations[id] = nil }
    unavailableJournals.formIntersection(retained)
    pending = pending.filter { retained.contains($0.key) }
    indicators.pendingChanged(obsolete)
  }
  var canReloadProfiles: Bool {
    !volumeWork && mounts.isEmpty && secondaryCopies.isEmpty && serverJobs.isEmpty
      && !copyWindows.working
  }
  func reloadProfiles() throws {
    guard canReloadProfiles else {
      throw Failure(L("Ejete os volumes e aguarde as transferências."))
    }
    profileList = ProfileList(defaults: Self.defaults, folder: Self.profileFolder)
    profiles = profileList.summaries
    profileIssue = profileList.error
    issues = [:]
    reports = [:]
    favoriteKeys = [:]
    alert = nil
    prunePending()
    refreshPending()
    // Rebuilding the list must not itself attach a volume.
    matchingNetworks = Set(profiles.lazy.filter { $0.auto && $0.conditional == true }.map(\.id))
    networkDecisions.removeAll()
    configureWiFi()
  }
  func runProfileRecovery(_ action: @escaping @MainActor (ProfileList) async throws -> Void) {
    guard profileRecovery == nil else { return }
    let list = profileList
    profileRecovery = Task {
      defer {
        if profileIssue != profileList.error { profileIssue = profileList.error }
        profileRecovery = nil
      }
      do {
        try Task.checkCancellation()
        guard profileList === list else { throw ProfileList.mismatch }
        try await action(list)
      } catch is CancellationError {
      } catch { alert = error.localizedDescription }
    }
  }

  func restoreProfiles(
    _ reviewed: [Summary], preserving copy: ConnectionRecord.ExportedOriginal?
  ) async throws {
    let list = profileList
    func requireAvailable() throws {
      guard profileList === list else { throw ProfileList.mismatch }
      guard canReloadProfiles else {
        throw Failure(L("Ejete os volumes e aguarde as transferências."))
      }
    }
    try requireAvailable()
    defer { if profileIssue != profileList.error { profileIssue = profileList.error } }
    try await list.restore(reviewed, preserving: copy, beforeCommit: requireAvailable)
    try reloadProfiles()
    try checkProfileList()
  }
  func checkProfileList() throws {
    defer { if profileIssue != profileList.error { profileIssue = profileList.error } }
    try profileList.check()
  }

  func checkProfilesForRead() async throws {
    let list = profileList
    defer { if profileIssue != profileList.error { profileIssue = profileList.error } }
    try await list.checkForRead()
    guard list === profileList else { throw ProfileList.mismatch }
  }
  func save(
    _ account: Account, restoring: SettingsArchive.Connection? = nil, restoreFavorites: Bool = false
  ) throws {
    defer { if profileIssue != profileList.error { profileIssue = profileList.error } }
    try profileList.check()
    let p = account.profile
    if restoring != nil, profiles.contains(where: { $0.id == p.id }) {
      throw Failure(L("Este nome já está em uso."))
    }
    try p.validate()
    guard mounts[p.id] == nil && working[p.id] == nil && unconfirmed[p.id] == nil else {
      throw Failure(L("Ejete o volume antes de editar."))
    }
    guard
      !profiles.contains(where: {
        $0.id != p.id && $0.name.localizedCaseInsensitiveCompare(p.name) == .orderedSame
      })
    else { throw Failure(L("Este nome já está em uso.")) }
    let previous = profiles.first(where: { $0.id == p.id })
    guard previous?.revision == p.catalogRevision else {
      throw Failure(L("A conexão mudou. Abra novamente os detalhes antes de continuar."))
    }
    let existing = try previous.map { try self.account(for: $0) }
    try account.checkCloudReplacement(of: existing)
    var saved = account
    saved.profile.catalogRevision = UUID()
    let s = Summary(saved.profile)
    var next = profiles
    if let i = next.firstIndex(where: { $0.id == p.id }) {
      guard next[i].kind == p.kind else { throw Failure(L("Protocolo incompatível.")) }
      next[i] = s
    } else {
      next.append(s)
    }
    try profileList.replace(
      next,
      checking: {
        if let previous = existing?.profile {
          try p.checkDestinationChange(from: previous)
        } else {
          guard try !EditSession.hasStoredFiles(p.id), try !Journal.hasPending(p.id)
          else { throw Failure(L("Este nome já está em uso.")) }
        }
      }
    ) {
      if p.kind != .demo {
        try saved.save()
      } else {
        Self.defaults.set(try JSONEncoder().encode(saved.profile), forKey: p.id.uuidString)
      }
    }
    existing?.retireCloudAccess(unlessKeptBy: saved)
    profiles = next
    refreshPending(p.id)
    if networkDecisions[p.id] != nil { networkDecisions[p.id] = nil }
    issues[p.id] = nil
    saveWarnings[p.id] = nil
    if p.kind != .crypt, restoreFavorites, let restoring, restoring.matches(p) {
      Self.defaults.set(restoring.favorites, forKey: p.favoritesKey)
    }
    configureWiFi()
  }
  func remove(_ id: UUID, expecting opened: Profile? = nil) throws {
    defer { if profileIssue != profileList.error { profileIssue = profileList.error } }
    try profileList.check()
    guard let current = profiles.first(where: { $0.id == id }) else {
      throw Failure(L("Item não encontrado."))
    }
    if let opened {
      guard opened.id == id, opened.kind == current.kind,
        opened.catalogRevision == current.revision
      else { throw ProfileList.mismatch }
    }
    guard mounts[id] == nil, working[id] == nil, unconfirmed[id] == nil
    else {
      throw Failure(L("Ejete e resolva as pendências antes de excluir."))
    }
    let removed = try account(for: current)
    let next = profiles.filter { $0.id != id }
    try profileList.replace(
      next,
      checking: {
        guard try !EditSession.hasStoredFiles(id) else {
          throw Failure(
            L("Há um disco de edição salvo. Preserve seus arquivos e remova o disco primeiro."))
        }
        guard try !Journal.hasPending(id) else {
          throw Failure(L("Ejete e resolva as pendências antes de excluir."))
        }
      }
    ) {
      if current.kind == .demo {
        Self.defaults.removeObject(forKey: id.uuidString)
      } else {
        try Vault.remove(id)
      }
      setMountCheck(id, to: .off)
      Self.defaults.removeObject(forKey: "checked-" + id.uuidString)
      Self.defaults.removeObject(forKey: OneDriveCopyWindow.preference(id))
      for key in Self.defaults.dictionaryRepresentation().keys
      where key.hasPrefix("favorites-" + id.uuidString + "-") {
        Self.defaults.removeObject(forKey: key)
      }
    }
    removed.retireCloudAccess()
    favoriteKeys[id] = nil
    issues[id] = nil
    saveWarnings[id] = nil
    profiles = next
    if networkDecisions[id] != nil { networkDecisions[id] = nil }
    prunePending()
    // Keep the activity history intact if the Keychain refuses deletion.
    do { try FileHistory.clear(profileID: id) } catch {
      alert = L("Conexão removida. Não foi possível limpar o histórico local.")
    }
    configureWiFi()
  }
  @discardableResult
  func reveal(
    _ id: UUID,
    open: @escaping @MainActor (URL) async throws -> Void = {
      _ = try await NSWorkspace.shared.open($0, configuration: .init())
    }
  ) -> Task<Void, Never>? {
    guard let instance = mountInstances[id], let point = mounts[id] else { return nil }
    return Task {
      guard mountInstances[id] == instance else { return }
      do {
        try await open(point)
      } catch {
        guard mountInstances[id] == instance, alert == nil else { return }
        alert = L("Não foi possível abrir o volume no Finder. Confira a conexão e tente novamente.")
      }
    }
  }
  func account(for summary: Summary) throws -> Account {
    try checkProfileList()
    let value: Account
    if summary.kind == .demo {
      guard let data = Self.defaults.data(forKey: summary.id.uuidString) else {
        throw Failure(L("Item não encontrado."))
      }
      value = Account(try JSONDecoder().decode(Profile.self, from: data))
    } else {
      value = try Account.load(summary.id)
    }
    guard let stored = profiles.first(where: { $0.id == summary.id }),
      stored.matches(value.profile),
      summary.kind == stored.kind, summary.revision == nil || summary.revision == stored.revision
    else { throw Failure(L("A conexão mudou. Abra novamente os detalhes antes de continuar.")) }
    return value
  }
  func mountFromShortcut(_ summary: Summary) async throws {
    try Task.checkCancellation()
    let id = summary.id
    guard working[id] == nil else { throw Failure(L("Volume ocupado.")) }
    if mounts[id] != nil { return }
    mount(summary, interactive: false, shortcut: true)
    if let job = mountJobs[id] {
      await withTaskCancellationHandler {
        await job.value
      } onCancel: {
        Task { @MainActor [weak self] in
          guard let self, self.mountJobs[id] == job else { return }
          self.cancelIndexing(id)
        }
      }
    }
    try Task.checkCancellation()
    guard mounts[id] != nil else {
      throw Failure(issues[id] ?? L("Monte manualmente para autorizar a cópia dos originais."))
    }
  }

  func mount(
    _ summary: Summary, interactive: Bool = true, local: Bool? = nil, shortcut: Bool = false
  ) {
    let id = summary.id
    guard mounts[id] == nil, working[id] == nil, unconfirmed[id] == nil else { return }
    working[id] = L("Abrindo conexão…")
    indexing.insert(id)
    // A reconnect after a failed flush is not a receipt for that file.
    issues[id] = saveWarnings[id]?.issue
    mountJobs[id] = Task { [self] in
      defer {
        if unconfirmed[id] == nil { working[id] = nil }
        mountJobs[id] = nil
        indexing.remove(id)
      }
      do {
        var account = try await accountForRead(summary)
        try Task.checkCancellation()
        guard mounts[id] == nil, unconfirmed[id] == nil else { throw Failure(L("Volume ocupado.")) }
        let requested = account.profile
        defer {
          if !interactive && !shortcut && requested.conditionalMount && mounts[id] != nil {
            let trigger = requested.automaticTrigger
            automaticTriggers[id] = trigger
            remember(L("Regra de montagem") + " · " + summary.name + " · " + trigger)
          }
        }
        indexing.remove(id)
        working[id] = L("Montando…")
        guard
          interactive || (shortcut && !account.profile.conditionalMount)
            || permitsAutomaticMount(account.profile)
        else {
          if shortcut { throw Failure(L("A rede atual não atende à regra de montagem.")) }
          return
        }
        favoriteKeys[id] = account.profile.kind == .crypt ? nil : account.profile.favoritesKey
        let defaults = Self.defaults
        if summary.kind.native {
          let point = try await Mount.attachShare(account.profile, interactive: interactive)
          shareChecks[id] = ShareCheck()
          mounts[id] = point
          return
        }
        if local != true { try account.profile.requireFTPConfirmation() }
        let useImage = account.profile.kind == .crypt || (local ?? account.profile.usesLocalDisk)
        if useImage && (local == true || !account.profile.writableDisk) {
          account.profile.readOnly = true
        }
        if !useImage && !summary.kind.cloud && Self.signedExtension
          && defaults.bool(forKey: "fskit")
          && summary.readOnly
          && summary.kind != .sftp
        {
          let resource = FSGenericURLResource(
            url: URL(
              string: "mountly://" + id.uuidString
                + (summary.kind == .demo ? "/demo?" + escape(summary.name) : ""))!
          )
          mounts[id] = try await FSClient.shared.mountSingleVolume(
            resource: resource, bundleID: "io.github.thiagomiranda3.Mountly.FileSystem", options: []
          )
          return
        }
        if account.profile.ttl == 0 { account.profile.ttl = defaults.integer(forKey: "ttl") }
        if account.profile.bandwidth == 0 {
          account.profile.bandwidth = defaults.integer(forKey: "rate")
        }
        let storage = try Storage(
          account, idleSeconds: defaults.integer(forKey: "idle"),
          blockKiB: defaults.integer(forKey: "cache"))
        let observation = beginOpening(storage)
        defer { endOpening(observation) }
        let session = storage.sessionGeneration
        let bridge: Bridge
        if useImage {
          indexing.insert(id)
          working[id] = L("Indexando…")
          if storage.profile.writableDisk {
            bridge = try await Bridge.editing(
              storage, session: session,
              approve: { [weak self] plan, legacy in
                await self?.approveOriginals(plan, legacy: legacy, interactive: interactive)
                  ?? false
              },
              progress: { [weak self] done, total in
                await self?.updatePreparation(id, done, total)
              })
          } else {
            bridge = try await Bridge.local(storage, session: session) { [weak self] count in
              await self?.catalogProgress(id, count)
            }
          }
          try Task.checkCancellation()
          indexing.remove(id)
          working[id] = L("Montando…")
        } else {
          _ = try await storage.list("", session: session)
          bridge = try Bridge(storage) { [weak self] event in
            // Keep a request's first and final events ordered even on a busy Mac.
            DispatchQueue.main.async { self?.changed(id, event) }
          }
        }
        // Building the catalog or preparing originals may take long enough
        // for another instance to replace this connection.
        try await requireCurrentProfile(requested)
        guard
          interactive || (shortcut && !account.profile.conditionalMount)
            || permitsAutomaticMount(account.profile)
        else {
          if shortcut { throw Failure(L("A rede atual não atende à regra de montagem.")) }
          return
        }
        let url = try await Mount.attach(bridge, session: session)
        // A path change *during* the system call must never hide a live
        // disk or cause a second attach. Keep it available for review.
        bridges[id] = bridge
        observeReadIssues(id, bridge: bridge)
        endOpening(observation)
        mounts[id] = url
        let changed = session != storage.sessionGeneration
        if changed { issues[id] = L("A sessão mudou durante a montagem. Reconecte o volume.") }
        if bridge.edits != nil
          && (account.profile.autoUpload == true || account.profile.historyOnly)
        {
          let uploads = AutomaticUploads(self, id: id)
          automatic[id] = uploads
          if changed && !uploads.historyOnly {
            uploads.pause(L("A sessão mudou. Confira o servidor antes de retomar o envio."))
          } else {
            uploads.start()
          }
        }
        if !changed { checkAfterConnecting(id, bridge: bridge) }
      } catch let blocked as Mount.Unconfirmed {
        hold(blocked, for: id)
        notify(summary.name, blocked.localizedDescription)
      } catch is CancellationError { return } catch {
        issues[id] = error.localizedDescription
        notify(summary.name, L("Não foi possível montar o volume."))
      }
    }
  }
  private func catalogProgress(_ id: UUID, _ count: Int) {
    guard indexing.contains(id), mountJobs[id]?.isCancelled != true else { return }
    working[id] = L("Indexando…") + " " + count.formatted()
  }
  private func updatePreparation(_ id: UUID, _ done: Int64, _ total: Int64) {
    guard indexing.contains(id) else { return }
    working[id] = L("Protegendo originais…") + " " + String(100 * done / max(total, 1)) + "%"
  }
  private func approveOriginals(_ plan: EditSession.OfflinePlan, legacy: Bool, interactive: Bool)
    -> Bool
  {
    #if DEBUG || MOUNTLY_BENCH
      if CommandLine.arguments.contains("--smoke-test") { return true }
    #endif
    guard interactive else {
      alert = L("Monte manualmente para autorizar a cópia dos originais.")
      return false
    }
    let dialog = NSAlert()
    dialog.messageText = L("Guardar os originais antes de editar?")
    let size = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
    dialog.informativeText =
      "\(plan.count) · \(size)\n"
      + L(
        "Para este modo de edição, o Mountly precisa baixar e verificar os originais no Mac. Para evitar a cópia, escolha somente leitura ou o modo de rede."
      )
      + (legacy
        ? "\n"
          + L(
            "Disco anterior sem referência completa. Continue apenas se os originais ainda forem os mesmos."
          ) : "")
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Baixar e verificar"))
    return dialog.runModal() == .alertSecondButtonReturn
  }
  func remountLocal(_ id: UUID) async {
    guard bridges[id]?.isLocal == true, bridges[id]?.edits == nil,
      let profile = profiles.first(where: { $0.id == id })
    else {
      return
    }
    await eject(id)
    if mounts[id] == nil { mount(profile, local: true) }
  }
  func reconnect(_ id: UUID) async {
    guard let bridge = bridges[id], working[id] == nil, transfers[id] == nil, copies[id] == nil
    else { return }
    clearListCheck(id)
    working[id] = L("Reconectando…")
    defer { working[id] = nil }
    do {
      bridge.storage.resetSession()
      _ = try await bridge.storage.list("")
      issues[id] = saveWarnings[id]?.issue
      checkAfterConnecting(id, bridge: bridge)
    } catch {
      if bridges[id] === bridge { issues[id] = error.localizedDescription }
    }
  }
  private func saveWarning(
    _ id: UUID, path: String, error: String, refused: Bool, localCopyVerified: Bool = false,
    recovery: FinderRecovery? = nil
  ) {
    let advice: String
    let action: FinderSaveWarnings.Advice
    let copy = recovery.flatMap { $0.matches(id, path: path) ? $0 : nil }
    if refused {
      action = .keepOriginal
      advice = L("Salve uma cópia local antes de fechar o arquivo.")
    } else if copy != nil {
      action = .exportCopy
      advice = L("O Mac guardou os dados recebidos. Salve uma cópia e confira o tamanho.")
    } else if localCopyVerified {
      action = .exportCopy
      advice = L("O Mac guardou uma cópia verificada. Abra “Ver pendências” para salvá-la.")
    } else {
      action = .checkPending
      advice = L("A cópia pode estar incompleta. Mantenha o original e confira as pendências.")
    }
    let issue = L("Falha ao salvar. ") + error + " " + advice
    fileWarning(
      id, path: path, operation: .save, issue: issue,
      history: path.remoteName.map { L("Falha ao enviar · ") + $0 } ?? issue,
      action: action,
      notice: (refused ? L("O envio não começou.") : L("O envio não foi confirmado.")) + " "
        + advice, recovery: copy)
  }

  /// Upload acknowledgements only resolve upload warnings. For moves
  /// and removals a later upload to the same path proves nothing about
  /// the other name, trash or history. Leave these for explicit review.
  private func fileWarning(
    _ id: UUID, path: String, operation: FinderSaveWarnings.Operation,
    issue: String, history: String, action: FinderSaveWarnings.Advice, notice: String,
    recovery: FinderRecovery? = nil
  ) {
    var warnings = saveWarnings[id] ?? FinderSaveWarnings()
    let record = warnings.record(path: path, issue: issue, operation: operation, recovery: recovery)
    let sendNotice = record && warnings.shouldNotify(action)
    saveWarnings[id] = warnings
    guard record else { return }
    issues[id] = issue
    remember(history)
    if sendNotice { notify("Mountly", notice) }
  }

  private func resolveWarning(
    _ id: UUID, _ action: (inout FinderSaveWarnings) -> Bool
  ) {
    guard var warnings = saveWarnings[id] else { return }
    let previous = warnings.issue
    guard action(&warnings) else { return }
    let latest = warnings.issue
    saveWarnings[id] = latest == nil ? nil : warnings
    if issues[id] == previous { issues[id] = latest }
  }

  func dismissSaveWarning(_ id: UUID, warning: UUID) {
    resolveWarning(id) { $0.dismiss(warning) }
  }

  func changed(_ id: UUID, _ event: UploadEvent) {
    let name = event.path.remoteName ?? ""
    switch event.stage {
    case .receiving: uploads[id, default: [:]][event.id] = UploadProgress(path: event.path)
    case .progress(let sample):
      updateUpload(id, key: event.id, sample: sample)
      return
    case .moving:
      uploads[id, default: [:]][event.id] = UploadProgress(
        path: event.path, total: 0, status: L("Movendo no S3…"))
    case .moved:
      uploads[id]?[event.id] = nil
      remember(L("Movido no S3 · ") + name)
      refreshPending(id)
    case .moveFailed(let error):
      uploads[id]?[event.id] = nil
      let message = L(
        "Movimentação sem confirmação. Confira os dois nomes no S3 e as pendências no Mac.")
      fileWarning(
        id, path: event.path, operation: .move, issue: message + " " + error,
        history: L("Confira a movimentação no S3 · ") + name, action: .checkMove, notice: message)
      refreshPending(id)
    case .s3DeletionFailed(let error):
      let message = L("Exclusão sem confirmação. Confira o arquivo e o histórico no S3.")
      fileWarning(
        id, path: event.path, operation: .removal, issue: message + " " + error,
        history: L("Confira a exclusão no S3 · ") + name, action: .checkHistory, notice: message)
    case .archiveMetadataKept:
      let info = L("Limpeza de metadados do ZIP bloqueada · __MACOSX")
      if !history.contains(where: { $0.text == info && $0.time.timeIntervalSinceNow > -30 }) {
        remember(info)
      }
      return
    case .deletionBlocked:
      let message = L(
        "O Mountly bloqueou a exclusão pelo Finder. Se estiver copiando, use outro nome para manter os dois arquivos."
      )
      fileWarning(
        id, path: event.path, operation: .removalReview, issue: message,
        history: L("Exclusão bloqueada · ") + name, action: .keepBoth, notice: message)
    case .retaining:
      uploads[id, default: [:]][event.id] = UploadProgress(
        path: event.path,
        total: 0, status: L("Conferindo lixeira…"))
    case .retained(let destination):
      uploads[id]?[event.id] = nil
      remember(L("Preservado na lixeira · ") + destination)
    case .saveAttributesFailed(let error):
      let message = L("Não foi possível confirmar as etiquetas. Confira o documento e os atributos de cada versão.")
      if saveWarnings[id] == nil { issues[id] = message + " " + error }
      remember(L("Confira os atributos · ") + name)
      notify("Mountly", message)
      refreshPending(id)
    case .saveFolderFailed(let error):
      let message = L("O documento foi salvo. Confira a pasta temporária no servidor.")
      if saveWarnings[id] == nil { issues[id] = message + " " + error }
      remember(L("Confira a pasta temporária · ") + name)
      notify("Mountly", message)
    case .retentionReview(let error):
      uploads[id]?[event.id] = nil
      let advice = L("Se estiver colando um arquivo, escolha “Manter Ambos” ou use outro nome.")
      fileWarning(
        id, path: event.path, operation: .removalReview, issue: error + " " + advice,
        history: L("Confira a versão · ") + name, action: .checkVersion,
        notice: L("Não foi possível confirmar a versão no servidor.") + " " + advice)
    case .retentionFailed(let error):
      uploads[id]?[event.id] = nil
      let message = L("Exclusão não confirmada. Confira a origem e a lixeira.")
      fileWarning(
        id, path: event.path, operation: .removal, issue: message + " " + error,
        history: L("Confira a lixeira · ") + name, action: .checkTrash, notice: message)
    case .confirmed:
      let request = uploads[id]?.removeValue(forKey: event.id)
      if event.provisional { break }
      if let size = event.confirmedBytes {
        let unit = size == 1 ? L(" byte no servidor · ") : L(" bytes no servidor · ")
        remember(size.formatted() + unit + name)
      } else {
        remember(L("Enviado · ") + name)
      }
      // Only a matching request may resolve an earlier failure. A
      // delayed or duplicated receipt can still be useful in history.
      if saveWarnings[id] != nil, let request, request.path.utf8.elementsEqual(event.path.utf8) {
        resolveWarning(id) { $0.confirmed(path: event.path, started: request.started) }
      }
      if event.needsFinderRefresh {
        let message = L(
          "Envio confirmado. O Finder pode mostrar o tamanho errado. Guarde o original, confira as pendências e reconecte o volume antes de copiar."
        )
        fileWarning(
          id, path: event.path, operation: .visibility, issue: message,
          history: L("Confira o tamanho no Finder · ") + name, action: .reconnect, notice: message)
      }
      refreshPending(id)
    case .openingBlocked:
      // Quick Look can request a write lock without ever writing. An
      // actual PUT or a stale version still gets the full warning path.
      let line = L("Edição bloqueada durante a leitura · ") + name
      if history.first?.text.utf8.elementsEqual(line.utf8) != true { remember(line) }
      return
    case .refused(let error):
      uploads[id]?[event.id] = nil
      saveWarning(id, path: event.path, error: error, refused: true)
    case .failed(let error):
      uploads[id]?[event.id] = nil
      saveWarning(
        id, path: event.path, error: error, refused: false,
        localCopyVerified: event.localCopyVerified, recovery: event.recovery)
      refreshPending(id)
    }
    indicators.changed(id)
    updateTransferSummary(id)
  }

  func sendingEdit(
    _ id: UUID, path: String, size: Int64,
    operation: (UploadReporter) async throws -> Void
  ) async throws {
    let key = UUID()
    uploads[id, default: [:]][key] = UploadProgress(
      path: path, total: size, status: L("Conferindo os dados…"))
    updateTransferSummary(id)
    indicators.changed(id)
    defer {
      uploads[id]?[key] = nil
      indicators.changed(id)
      updateTransferSummary(id)
    }
    let reporter = UploadReporter { [weak self] sample in
      DispatchQueue.main.async { self?.updateUpload(id, key: key, sample: sample) }
    }
    try await operation(reporter)
  }

  private func updateUpload(_ id: UUID, key: UUID, sample: UploadSample) {
    // Never reinsert a completed job, even if its final sample arrives late.
    guard var job = uploads[id]?[key], job.observe(sample) else { return }
    uploads[id]?[key] = job
    updateTransferSummary(id)
  }

  private func updateTransferSummary(_ id: UUID) {
    let states = uploads[id] ?? [:]
    let finished = states.isEmpty && transfers[id] != nil
    transfers[id] =
      states.count > 1 ? String(states.count) + L(" envios") : states.values.first?.status
    if finished { automatic[id]?.schedule() }
  }
  func notify(_ title: String, _ message: String) {
    guard Self.defaults.bool(forKey: "notifications") else { return }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = message
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
  }
  func eject(_ id: UUID) async {
    guard working[id] == nil, mounts[id] != nil else { return }
    do {
      try await ejectChecked(id, confirm: { $0.confirm() })
    } catch is CancellationError {
    } catch {
      if mounts[id] != nil { alert = error.localizedDescription }
    }
  }

  // A nil confirmation is the noninteractive Shortcuts policy. Reserve
  // just this mount before the first suspension, including any alert.
  func ejectChecked(_ id: UUID, confirm: (@MainActor (EjectionNotice) async throws -> Bool)?)
    async throws
  {
    guard working[id] == nil else { throw Failure(L("Volume ocupado.")) }
    guard let url = mounts[id] else { return }
    let check = EjectionCheck(self, id: id, url: url)
    try check.requireIdle()
    var phase = check.phase
    working[id] = phase
    await check.observer?.beginEjection()
    defer {
      check.observer?.endEjection()
      if working[id] == phase { working[id] = nil }
    }
    try await check.approve(confirm: confirm)
    try check.revalidate()
    phase = L("Ejetando…")
    working[id] = phase
    do {
      #if DEBUG
        try await beforeEject?(id)
      #endif
      if check.bridge?.isLocal == true {
        // NSWorkspace may remove the bridge before diskutil exits. Keep
        // the session lock through the final read and atomic state update.
        let edits = check.bridge?.edits
        try await Mount.ejectImage(url, owner: check.bridge)
        if check.mounted { unmounted(id, url) }
        do { try await edits?.sealAfterEjection(url) } catch {
          alert =
            L(
              "Disco ejetado sem confirmação de integridade. Revise as edições na próxima montagem."
            ) + " " + error.localizedDescription
        }
      } else {
        try await Mount.detach(url, owner: check.bridge)
        if check.mounted { unmounted(id, url) }
      }
    } catch {
      if check.mounted {
        // Finder can also win the race *before* the helper starts. Reconcile
        // every failure without replaying the eject or sealing the shadow.
        await receivedUnmount(url, afterFailure: true)
      }
      if check.mounted || (mounts[id] == nil && unconfirmed[id] == nil) {
        issues[id] = error.localizedDescription
      }
      throw error
    }
  }

  func hold(_ pending: Mount.Unconfirmed, for id: UUID) {
    unconfirmed[id] = pending
    working[id] = L("Aguardando ejeção")
    issues[id] = pending.localizedDescription
  }

  func recheckEjection(_ id: UUID) async {
    guard let pending = unconfirmed[id], checkingEjections.insert(id).inserted else { return }
    defer { checkingEjections.remove(id) }
    guard await pending.releaseIfDetached(), unconfirmed[id] === pending else { return }
    unconfirmed[id] = nil
    if working[id] == L("Aguardando ejeção") { working[id] = nil }
    issues[id] = saveWarnings[id]?.issue
    refreshPending(id)
  }

  // Workspace can deliver a previous disk's notification after the same
  // profile has been remounted. A URL alone is not proof of an ejection.
  func receivedUnmount(_ url: URL, afterFailure: Bool = false) async {
    if let id = unconfirmed.first(where: { $0.value.includes(url) })?.key {
      await recheckEjection(id)
    }
    guard let (id, point) = mounts.first(where: { Mount.samePoint($0.value, url) }),
      let instance = mountInstances[id],
      afterFailure || working[id] != L("Ejetando…"),
      let presence = try? await Mount.presence(point, owner: bridges[id]), presence != .present,
      mountInstances[id] == instance, mounts[id] == point
    else { return }
    var pending: Mount.Unconfirmed?
    if let bridge = bridges[id],
      presence == .replaced || bridge.edits != nil || (afterFailure && bridge.isLocal)
    {
      let state = Mount.Unconfirmed(holding: bridge)
      if !(await state.detached()) { pending = state }
    }
    guard mountInstances[id] == instance, afterFailure || working[id] != L("Ejetando…") else {
      return
    }
    unmounted(id, point, preserving: pending)
  }

  private func unmounted(_ id: UUID, _ url: URL, preserving pending: Mount.Unconfirmed? = nil) {
    guard mounts[id] == url else { return }
    // A user can mount and eject before the first path or Keychain
    // evaluation returns. Treat the current rule as consumed until a
    // subsequent evaluation observes that it no longer matches.
    if networkDecisions[id] == nil || networkDecisions[id] == .unreadable,
      profiles.contains(where: { $0.id == id && $0.auto && $0.conditional == true })
    {
      matchingNetworks.insert(id)
    }
    automaticTriggers[id] = nil
    clearListCheck(id)
    reports[id] = nil
    serverJobs[id]?.cancel()
    if recoveryJobs[id]?.requiresMount == true { cancelRecovery(id) }
    shareChecks.removeValue(forKey: id)?.cancel()
    favoriteKeys[id] = nil
    automatic.removeValue(forKey: id)?.stop()
    automaticStatus[id] = nil
    dropQueuedCopies(id)
    copies[id]?.control.cancel()
    secondaryCopies[id]?.control.cancel()
    readObservers[id] = nil
    if readIssues[id] != nil { readIssues[id] = nil }
    if let bridge = bridges.removeValue(forKey: id) {
      if pending == nil {
        bridge.storage.resetSession()
        bridge.finishUnmount()
      }
      observeSessions()
    }
    mounts[id] = nil
    // The macOS WebDAV client can eject itself immediately after a failed save.
    issues[id] = saveWarnings[id]?.issue
    if let pending { hold(pending, for: id) }
    refreshPending(id)
  }
  private let cacheQueue = DispatchQueue(label: "Mountly.cache", qos: .utility)
  func selectCacheFolder(_ location: CacheLocation?, mib: Int) throws {
    if let location {
      let data = try PropertyListEncoder().encode(location)
      Self.defaults.set(data, forKey: CacheFolder.key)
    } else {
      Self.defaults.removeObject(forKey: CacheFolder.key)
    }
    cacheFolder = CacheFolder.read()
    configureCache(mib)
  }

  func clearDiskCache() async -> Bool {
    guard cacheFolder != .unavailable else { return false }
    return await withCheckedContinuation { continuation in
      cacheQueue.async { continuation.resume(returning: BlockCache.shared.purge()) }
    }
  }

  func configureCache(_ mib: Int, reserveGiB: Int? = nil, days: Int? = nil) {
    let bytes = min(8192, max(0, mib)) * 1024 * 1024
    let free = min(1024, max(0, reserveGiB ?? Self.defaults.integer(forKey: "reserveGiB")))
    let ttl = min(365, max(0, days ?? Self.defaults.integer(forKey: "cacheDays")))
    let selected = cacheFolder
    if bytes > 0, selected.location != nil {
      if cacheArrival == nil {
        cacheArrival = NSWorkspace.shared.notificationCenter.publisher(
          for: NSWorkspace.didMountNotification
        )
        .receive(on: cacheQueue).sink { _ in BlockCache.shared.reconsiderVolume() }
      }
    } else {
      cacheArrival = nil
    }
    cacheQueue.async {
      BlockCache.shared.configure(
        bytes: selected == .unavailable ? 0 : bytes, reserveBytes: Int64(free) << 30,
        lifetime: TimeInterval(ttl * 86400), location: selected.location)
    }
  }
  func clear() { for bridge in bridges.values { bridge.storage.refresh() } }
  func quit() {
    guard !busy else {
      alert = L("Aguarde a operação atual terminar.")
      return
    }
    Task {
      for id in Array(mounts.keys) { await eject(id) }
      if mounts.isEmpty {
        NSApp.terminate(nil)
      } else {
        alert = L("Há volumes montados. Feche os arquivos em uso e tente ejetar novamente.")
      }
    }
  }
  func preferences() {
    if settings == nil {
      let window = NSWindow(
        contentViewController: NSHostingController(rootView: Preferences(model: self)))
      window.title = L("Ajustes do Mountly")
      window.styleMask = [.titled, .closable, .miniaturizable]
      window.isReleasedWhenClosed = false
      window.center()
      settings = window
    }
    NSApp.activate(ignoringOtherApps: true)
    settings?.makeKeyAndOrderFront(nil)
  }
}

extension Manager {
  private func canChangeDisk(_ summary: Summary) -> Bool {
    let id = summary.id
    return profiles.contains(summary) && mounts[id] == nil && canReviewPending(id)
      && unconfirmed[id] == nil && profileIssue == nil
      && EditSession.exists(id) && summary.editingDisk == true
  }

  /// Read the saved format only on request. Do not decode a large
  /// offline index while rendering a row or polling an idle mount.
  func checkDiskFormat(
    _ summary: Summary,
    present: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
  ) {
    guard canChangeDisk(summary) else { return }
    let id = summary.id
    working[id] = L("Verificando formato…")
    indexing.insert(id)
    mountJobs[id] = Task {
      let result: Result<DiskExpansion.Format, Error>
      do {
        result = .success(try await DiskExpansion.format(id))
      } catch {
        result = .failure(error)
      }
      indexing.remove(id)
      mountJobs[id] = nil
      working[id] = nil
      guard !Task.isCancelled, canChangeDisk(summary) else { return }
      switch result {
      case .success(.hfs):
        alert = L("Este disco já usa HFSX. Não há nada para converter.")
      case .success(.unsealed):
        alert = L(
          "Este disco exFAT é anterior às verificações de integridade. Preserve a pasta do disco e exporte as edições antes de criar outro. A conversão direta está indisponível."
        )
      case .success(.exfat):
        changeDisk(
          summary, to: summary.editCapacity ?? .standard, upgrading: true, present: present)
      case .failure(let error):
        alert = error.localizedDescription
      }
    }
  }

  private func expanding(_ id: UUID, _ step: DiskExpansion.Step, upgrading: Bool) {
    guard indexing.contains(id), mountJobs[id]?.isCancelled != true else { return }
    switch step {
    case .preparing:
      working[id] = upgrading ? L("Preparando conversão…") : L("Preparando ampliação…")
    case .copying: working[id] = L("Copiando edições locais…")
    case .checking: working[id] = L("Conferindo o novo disco…")
    case .replacing:
      indexing.remove(id)
      working[id] = upgrading ? L("Concluindo conversão…") : L("Concluindo ampliação…")
    }
  }

  func expand(_ summary: Summary, to capacity: EditCapacity) {
    changeDisk(summary, to: capacity, upgrading: false) { $0.runModal() }
  }

  private func changeDisk(
    _ summary: Summary, to capacity: EditCapacity, upgrading: Bool,
    present: @MainActor (NSAlert) -> NSApplication.ModalResponse
  ) {
    let id = summary.id
    guard canChangeDisk(summary) else { return }
    let dialog = NSAlert()
    dialog.messageText =
      upgrading
      ? String(format: L("Converter “%@” de exFAT para HFSX?"), summary.name)
      : String(format: L("Ampliar o disco para %d GiB?"), capacity.rawValue)
    dialog.informativeText =
      upgrading
      ? String(
        format: L(
          "No exFAT, leituras simultâneas podem omitir itens de pastas grandes. Prepare o disco para uso offline e reserve %d GiB livres. A capacidade não muda. O HFSX diferencia maiúsculas e minúsculas, registra datas em segundos e remove a permissão de execução simulada do exFAT. O original ficará em “Mostrar discos anteriores”. Compare o conteúdo antes de retomar os envios."
        ), capacity.rawValue * 2 + 1)
      : L(
        "O Mountly vai conferir os arquivos offline, incluindo edições locais. Mantenha o Mac ligado e os discos livres durante a operação. A versão anterior ficará em “Mostrar discos anteriores”. Revise as edições antes de retomar o envio automático."
    )
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: upgrading ? L("Converter") : L("Ampliar"))
    guard present(dialog) == .alertSecondButtonReturn, canChangeDisk(summary) else { return }
    working[id] = upgrading ? L("Preparando conversão…") : L("Preparando ampliação…")
    indexing.insert(id)
    mountJobs[id] = Task {
      defer {
        indexing.remove(id)
        mountJobs[id] = nil
        if unconfirmed[id] == nil { working[id] = nil }
        refreshPending(id)
      }
      do {
        var credentials = try await accountForRead(summary)
        try Task.checkCancellation()
        let requested = credentials.profile
        let receipt = try await DiskExpansion.run(
          credentials, to: capacity, upgrading: upgrading
        ) { [weak self] step in
          try Task.checkCancellation()
          guard let self else { throw CancellationError() }
          if step == .replacing { try await self.requireCurrentProfile(requested) }
          await self.expanding(id, step, upgrading: upgrading)
        }
        working[id] = nil
        if !upgrading {
          credentials.profile.editCapacity = capacity
          do {
            try save(credentials)
          } catch {
            alert = L(
              "O disco foi ampliado, mas não foi possível atualizar a capacidade na configuração.")
          }
        }
        if receipt.synchronized {
          let message =
            upgrading
            ? L(
              "Disco convertido para HFSX. Monte e use “Comparar conteúdo” antes de retomar o envio automático."
            )
            : L("Disco ampliado. Monte e revise as edições antes de retomar o envio automático.")
          remember(message)
          if alert == nil { alert = message }
        } else {
          alert = L(
            "O macOS não confirmou a gravação final do novo disco. Preserve as duas versões e confira o disco."
          )
        }
      } catch let blocked as Mount.Unconfirmed {
        hold(blocked, for: id)
        alert = blocked.localizedDescription
      } catch is CancellationError {
        remember(
          upgrading
            ? L("Conversão cancelada. O disco original foi preservado.")
            : L("Ampliação cancelada. O disco original foi preservado."))
      } catch {
        alert = error.localizedDescription
      }
    }
  }
}
