import CoreLocation
import CoreWLAN
import MountCore

/// Subscribed only while at least one saved profile has a network condition.
/// No location updates and no polling. A network change never ejects open files.
@MainActor final class WiFiMonitor: NSObject, CLLocationManagerDelegate, CWEventDelegate {
  private let location = CLLocationManager()
  private let client = CWWiFiClient.shared()
  private var listening = false
  private var last: String?
  var changed: (() -> Void)?
  var current: String? {
    guard listening,
      location.authorizationStatus == .authorizedAlways
    else { return nil }
    return client.interface()?.ssid()
  }
  override init() {
    super.init()
    location.delegate = self
  }
  func authorize() throws {
    if location.authorizationStatus == .notDetermined {
      location.requestWhenInUseAuthorization()
    } else if location.authorizationStatus == .denied || location.authorizationStatus == .restricted
    {
      throw Failure(
        L("Permita o acesso à localização nos Ajustes do Sistema para identificar a rede."))
    }
  }
  func monitor(_ enabled: Bool) throws {
    guard enabled != listening else { return }
    if enabled {
      client.delegate = self
      try client.startMonitoringEvent(with: .ssidDidChange)
      listening = true
      change()
    } else {
      try client.stopMonitoringEvent(with: .ssidDidChange)
      client.delegate = nil
      listening = false
      last = nil
    }
  }
  private func change() {
    guard listening else { return }
    let name = current
    guard name?.data(using: .utf8) != last?.data(using: .utf8) else { return }
    last = name
    changed?()
  }
  nonisolated func ssidDidChangeForWiFiInterface(withName name: String) {
    Task { @MainActor in self.change() }
  }
  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    Task { @MainActor in self.change() }
  }
}

extension Manager {
  func configureWiFi() {
    observeSessions()
    if profiles.contains(where: { $0.auto && $0.vpnRequired == true }) {
      if vpn == nil { vpn = VPNMonitor() }
    } else { vpn = nil }
    scheduleNetworkRules()
    let enabled = profiles.contains { $0.auto && ($0.namedWiFi ?? $0.conditional) == true }
    if !enabled && wifi == nil { return }
    if wifi == nil {
      wifi = WiFiMonitor()
      wifi?.changed = { [weak self] in self?.scheduleNetworkRules() }
    }
    do { try wifi?.monitor(enabled) } catch { alert = error.localizedDescription }
  }
  func permitsAutomaticMount(_ profile: Profile) -> Bool {
    if !profile.conditionalMount { return profile.auto }
    #if DEBUG
      if profile.kind == .demo, let simulatedNetwork {
        return profile.allowsAutomaticMount(simulatedNetwork)
      }
    #endif
    let ssid = profile.wifiRequired ? wifi?.current : nil
    let connected = profile.networkRule == .vpn && vpn?.connected == true
    return profile.allowsAutomaticMount(sessionEvents?.conditions(ssid: ssid, vpn: connected))
  }

  func scheduleNetworkRules() {
    ruleEvaluation?.cancel()
    let candidates = profiles.filter { $0.auto && $0.conditional == true }
    matchingNetworks.formIntersection(candidates.map(\.id))
    guard !candidates.isEmpty else {
      ruleEvaluation = nil
      return
    }
    // Suppress intermediate path and SSID notifications during handover.
    ruleEvaluation = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(1)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      for summary in candidates {
        do {
          try Task.checkCancellation()
          let profile = try await self.accountForRead(summary).profile
          try Task.checkCancellation()
          guard self.permitsAutomaticMount(profile) else {
            self.matchingNetworks.remove(summary.id)
            continue
          }
          // Manual eject stays effective until the rule stops matching.
          guard self.matchingNetworks.insert(summary.id).inserted,
            self.mounts[summary.id] == nil, self.working[summary.id] == nil
          else { continue }
          self.remember(
            L("Regra de montagem") + " · " + summary.name + " · "
              + (profile.networkRule?.title ?? L("Rede Wi-Fi configurada")))
          self.mount(summary, interactive: false)
        } catch is CancellationError {
          return
        } catch {
          guard !Task.isCancelled else { return }
          self.alert = error.localizedDescription
        }
      }
    }
  }
  func authorizeWiFi() throws {
    if wifi == nil {
      wifi = WiFiMonitor()
      wifi?.changed = { [weak self] in self?.scheduleNetworkRules() }
    }
    try wifi?.authorize()
  }
}

extension MountNetwork {
  var title: String {
    switch self {
    case .wireless: L("Somente Wi-Fi")
    case .ethernet: L("Somente Ethernet")
    case .vpn: L("VPN do sistema conectada")
    case .standard: L("Sem restrição de dados")
    }
  }
}
