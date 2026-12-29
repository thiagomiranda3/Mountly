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
        .sink { _ in
          Task { @MainActor in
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
  func observeSessions() {
    let enabled =
      bridges.values.contains { $0.storage.profile.kind != .demo }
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
    dropQueuedCopies()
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
