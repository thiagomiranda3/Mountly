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
  var connected: ((String) -> Void)?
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
    let name = client.interface()?.ssid()
    guard name != last else { return }
    last = name
    if let name, !name.isEmpty { connected?(name) }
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
    let enabled = profiles.contains { $0.auto && $0.conditional == true }
    if !enabled && wifi == nil { return }
    if wifi == nil {
      wifi = WiFiMonitor()
      wifi?.connected = { [weak self] name in self?.join(name) }
    }
    do { try wifi?.monitor(enabled) } catch { alert = error.localizedDescription }
  }
  func join(_ name: String) {
    for summary in profiles
    where summary.auto && summary.conditional == true && mounts[summary.id] == nil {
      do {
        let account = try account(for: summary)
        if account.profile.matchesWiFi(name) { mount(summary, interactive: false) }
      } catch { alert = error.localizedDescription }
    }
  }
  func authorizeWiFi() throws {
    if wifi == nil {
      wifi = WiFiMonitor()
      wifi?.connected = { [weak self] name in self?.join(name) }
    }
    try wifi?.authorize()
  }
}
