import AppKit
import BadgeKit
import Combine
import FinderSync
import MountCore

@MainActor final class FinderIndicators {
  static let plugin = Bundle.main.builtInPlugInsURL?.appendingPathComponent(
    "MountlyFinder.appex", isDirectory: true)
  static let available =
    plugin.map { Bundle(url: $0)?.bundleIdentifier == IndicatorService.plugin } ?? false
  private static let requirement = plugin.flatMap {
    IndicatorService.requirement(for: $0, identifier: IndicatorService.plugin)
  }
  private var views: [UUID: Channel] = [:]
  private var tokens: [AnyCancellable] = []
  private struct Preview {
    let instance: UUID
    let generation: UInt64
    let marks: FinderMarks
  }
  private var pending: [UUID: Preview] = [:]
  private var epochs = [UUID: UUID]()

  func journal(_ storage: Storage, instance: UUID, generation: UInt64, count: Int)
    async throws -> FinderMarks
  {
    let profile = storage.profile
    guard count > 0, profile.canWrite else { return FinderMarks() }
    if let known = pending[profile.id],
      known.instance == instance, known.generation == generation
    {
      return known.marks
    }
    let last = epochs[profile.id] ?? UUID()
    epochs[profile.id] = last
    let value = try await Self.readJournal(storage, generation: generation)
    try Task.checkCancellation()
    guard last == epochs[profile.id], storage.sessionGeneration == generation
    else { throw FinderSelection.invalid }
    pending[profile.id] = Preview(instance: instance, generation: generation, marks: value)
    return value
  }

  func pendingChanged(_ ids: [UUID]) {
    for id in ids {
      epochs[id] = nil
      pending[id] = nil
      changed(id)
    }
  }

  /// LaunchServices can start Finder Sync after the mount, or restart it
  /// after a Finder relaunch. Reconnect on an event, never on a polling loop.
  func sync(_ model: Manager) {
    // A Services-menu request can populate the preview even when the
    // optional Finder extension is disabled and there is no channel.
    for id in epochs.keys where model.mounts[id] == nil {
      epochs[id] = nil
      pending[id] = nil
    }
    for id in views.keys where views[id]?.bridge !== model.bridges[id] || model.mounts[id] == nil {
      views.removeValue(forKey: id)?.stop()
      epochs[id] = nil
      pending[id] = nil
    }
    if model.mounts.isEmpty {
      tokens.removeAll()
      pending.removeAll()
      epochs.removeAll()
      return
    }
    guard Self.available else { return }
    if tokens.isEmpty {
      tokens = [
        DistributedNotificationCenter.default().publisher(for: IndicatorService.ready)
          .sink { [weak model] _ in
            Task { @MainActor in
              if let model { model.indicators.sync(model) }
            }
          },
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
          .sink { [weak model] _ in
            Task { @MainActor in
              if let model { model.indicators.sync(model) }
            }
          },
      ]
    }
    guard FIFinderSyncController.isExtensionEnabled else {
      for view in views.values { view.stop() }
      views.removeAll()
      return
    }
    guard let requirement = Self.requirement else { return }
    let volumes = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Volumes",
      isDirectory: true)
    for (id, url) in model.mounts where views[id] == nil {
      guard let bridge = model.bridges[id], let name = FinderRoots.relative(url, to: volumes),
        FinderRoots.validVolume(name)
      else { continue }
      let channel = Channel(model: model, id: id, bridge: bridge)
      views[id] = channel
      channel.start(folder: volumes, name: name, requirement: requirement)
    }
  }

  func changed(_ id: UUID? = nil) {
    if let id { views[id]?.refresh() } else { for view in views.values { view.refresh() } }
  }

  func copiesChanged(_ before: [UUID: CopyJob], _ after: [UUID: CopyJob]) {
    for (id, view) in views {
      let a = before[id]
      let b = after[id]
      if a?.indicating != b?.indicating || a?.control !== b?.control { view.refresh() }
    }
  }

  @MainActor private final class Channel {
    weak var model: Manager?
    let id: UUID
    weak var bridge: Bridge?
    private var connection: NSXPCConnection?
    private var visible: VisibleItems?
    private var opening: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var warnings: Task<Void, Never>?
    private var generation = UUID()
    private var sent: [FinderMark]?

    init(model: Manager, id: UUID, bridge: Bridge) {
      self.model = model
      self.id = id
      self.bridge = bridge
    }

    func start(folder: URL, name: String, requirement: String) {
      opening = Task { @MainActor [weak self] in
        do {
          // Service discovery only touches the local parent of the mounts.
          let services = try await FileManager.default.fileProviderServicesForItem(at: folder)
          guard !Task.isCancelled, let service = services[IndicatorService.name] else {
            self?.stop()
            return
          }
          let connection = try await service.fileProviderConnection()
          guard let self, !Task.isCancelled else {
            connection.invalidate()
            return
          }
          self.connection = connection
          IndicatorService.configure(connection, requirement: requirement)
          connection.exportedObject = IndicatorHostReceiver { [weak self] value in
            Task { @MainActor in self?.observe(value) }
          }
          connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
          connection.invalidationHandler = { [weak self] in
            Task { @MainActor in self?.stop() }
          }
          connection.resume()
          self.remote()?.activate(name)
        } catch { self?.stop() }
      }
    }

    private func remote() -> IndicatorView? {
      connection?.remoteObjectProxyWithErrorHandler { [weak connection] _ in
        connection?.invalidate()
      } as? IndicatorView
    }

    private func observe(_ next: VisibleItems) {
      guard let bridge, connection != nil else { return }
      visible = next
      sent = nil
      work?.cancel()
      work = nil
      if next.paths.isEmpty {
        warnings?.cancel()
        warnings = nil
        return
      }
      if warnings == nil {
        let events = bridge.storage.readActivity.warningEvents()
        warnings = Task { @MainActor [weak self] in
          for await _ in events {
            guard let self, !Task.isCancelled else { return }
            self.refresh()
          }
        }
      }
      refresh()
    }

    func refresh() {
      guard let visible, !visible.paths.isEmpty, connection != nil else { return }
      let token = UUID()
      generation = token
      work?.cancel()
      work = Task { @MainActor [weak self] in
        do {
          try await Task.sleep(for: .milliseconds(65))
          guard let self, let model = self.model, let bridge = self.bridge else { return }
          let resolved = visible.paths.map(bridge.indicatorPath)
          let paths = resolved.compactMap { $0 }
          let marks = try await model.finderState(self.id, bridge: bridge, paths: paths)
          guard !Task.isCancelled, self.generation == token, self.visible?.id == visible.id
          else { return }
          var iterator = marks.makeIterator()
          let result = resolved.map { $0 == nil ? FinderMark.none : (iterator.next() ?? .none) }
          guard self.sent != result, let bytes = visible.response(result) else { return }
          self.sent = result
          self.remote()?.apply(bytes)
        } catch {}
      }
    }

    func stop() {
      if let owner = model?.indicators, owner.views[id] === self { owner.views[id] = nil }
      opening?.cancel()
      warnings?.cancel()
      work?.cancel()
      connection?.invalidate()
      connection = nil
      visible = nil
      sent = nil
    }
  }
}
