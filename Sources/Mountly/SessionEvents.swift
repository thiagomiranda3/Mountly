import AppKit
import Combine
import MountCore
import Network

/// No timer or reachability probes. Discard sessions on network changes and
/// sleep/wake. A new remote login happens only on the next filesystem access.
@MainActor final class SessionEvents {
  private var observers = Set<AnyCancellable>()
  private let monitor = NWPathMonitor()
  private var lastPath: NWPath?
  func conditions(ssid: String?, vpn: Bool) -> NetworkConditions? {
    let path = monitor.currentPath
    guard let lastPath, path == lastPath, path.status == .satisfied else { return nil }
    return NetworkConditions(
      wireless: path.usesInterfaceType(.wifi),
      ethernet: path.usesInterfaceType(.wiredEthernet),
      standard: !path.isExpensive && !path.isConstrained, ssid: ssid, vpn: vpn)
  }
  init(
    reset: @escaping @MainActor @Sendable () -> Void,
    changed: @escaping @MainActor @Sendable () -> Void
  ) {
    for event in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
      NSWorkspace.shared.notificationCenter.publisher(for: event)
        .sink { [weak self] _ in
          Task { @MainActor [weak self] in
            guard self != nil else { return }
            reset()
            if event == NSWorkspace.didWakeNotification { changed() }
          }
        }.store(in: &observers)
    }
    monitor.pathUpdateHandler = { [weak self] path in
      Task { @MainActor in
        guard let self else { return }
        guard self.lastPath != path else { return }
        defer {
          self.lastPath = path
          changed()
        }
        if let previous = self.lastPath, previous != path { reset() }
      }
    }
    monitor.start(queue: DispatchQueue(label: "Mountly.Network", qos: .utility))
  }
  deinit { monitor.cancel() }
}

extension Manager {
  struct OpeningSession {
    let storage: Storage
    let expired: (@MainActor () -> Void)?
  }

  // Two windows may browse the same profile. End exactly the lifetime
  // that started here, independently of the volume or the profile ID.
  func beginOpening(_ storage: Storage, expired: (@MainActor () -> Void)? = nil) -> UUID {
    let id = UUID()
    openingSessions[id] = OpeningSession(storage: storage, expired: expired)
    observeSessions()
    return id
  }

  func endOpening(_ id: UUID) {
    guard openingSessions.removeValue(forKey: id) != nil else { return }
    observeSessions()
  }

  func observeSessions() {
    let enabled =
      openingSessions.values.contains { $0.storage.profile.kind != .demo }
      || bridges.values.contains { $0.storage.profile.kind != .demo }
      || profiles.contains { $0.auto && $0.conditional == true }
    if enabled && sessionEvents == nil {
      sessionEvents = SessionEvents(
        reset: { [weak self] in self?.invalidateSessions() },
        changed: { [weak self] in self?.scheduleNetworkRules() })
    } else if !enabled {
      sessionEvents = nil
    }
  }
  func invalidateSessions() {
    copyWindows.sessionChanged()
    dropQueuedCopies()
    for id in Array(listChecks.keys) { clearListCheck(id) }
    for pending in openingSessions.values {
      pending.storage.resetSession()
      pending.expired?()
    }
    for bridge in bridges.values { bridge.storage.resetSession() }
    indicators.pendingChanged(Array(bridges.keys))
    for uploads in automatic.values { uploads.sessionChanged() }
  }
  func copyLocation(_ id: UUID) {
    guard let url = mounts[id] else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url.path, forType: .string)
  }
}
