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
  init(reset: @escaping @MainActor @Sendable () -> Void) {
    for event in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
      NSWorkspace.shared.notificationCenter.publisher(for: event)
        .sink { _ in Task { @MainActor in reset() } }.store(in: &observers)
    }
    monitor.pathUpdateHandler = { [weak self] path in
      Task { @MainActor in
        guard let self else { return }
        defer { self.lastPath = path }
        if let previous = self.lastPath, previous != path { reset() }
      }
    }
    monitor.start(queue: DispatchQueue(label: "Mountly.Network", qos: .utility))
  }
  deinit { monitor.cancel() }
}

extension Manager {
  func observeSessions() {
    let enabled = bridges.values.contains { $0.storage.profile.kind != .demo }
    if enabled && sessionEvents == nil {
      sessionEvents = SessionEvents { [weak self] in self?.invalidateSessions() }
    } else if !enabled {
      sessionEvents = nil
    }
  }
  func invalidateSessions() {
    for bridge in bridges.values { bridge.storage.resetSession() }
    for uploads in automatic.values { uploads.sessionChanged() }
  }
  func copyLocation(_ id: UUID) {
    guard let url = mounts[id] else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url.path, forType: .string)
  }
}
