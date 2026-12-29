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
  private var lastNeedsAuthorization: Bool?
  var changed: (() -> Void)?
  var needsAuthorization: Bool { location.authorizationStatus != .authorizedAlways }
  var current: String? {
    guard listening, !needsAuthorization else { return nil }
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
      lastNeedsAuthorization = nil
    }
  }
  private func change() {
    guard listening else { return }
    let name = current
    let needsAccess = needsAuthorization
    guard
      needsAccess != lastNeedsAuthorization
        || name?.data(using: .utf8) != last?.data(using: .utf8)
    else { return }
    last = name
    lastNeedsAuthorization = needsAccess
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
    decision(for: profile) == .allowed
  }
  private func decision(for profile: Profile) -> MountDecision {
    if !profile.conditionalMount { return profile.automaticMountDecision(nil) }
    #if DEBUG
      if profile.kind == .demo, let simulatedNetwork {
        return profile.automaticMountDecision(simulatedNetwork)
      }
    #endif
    let ssid = profile.wifiRequired ? wifi?.current : nil
    let connected = profile.networkRule == .vpn && vpn?.connected == true
    return profile.automaticMountDecision(sessionEvents?.conditions(ssid: ssid, vpn: connected))
  }

  func ruleCaption(_ summary: Summary) -> String? {
    let id = summary.id
    guard summary.auto && summary.conditional == true else { return nil }
    if mounts[id] != nil {
      return automaticTriggers[id].map { L("Regra usada") + " · " + $0 }
    }
    guard working[id] == nil && issues[id] == nil && profileIssue == nil else { return nil }
    return networkDecisions[id]?.caption ?? L("Verificando a rede…")
  }

  private func report(_ notice: RuleNotice, for id: UUID) {
    if networkDecisions[id] != notice { networkDecisions[id] = notice }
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
          let decision = self.decision(for: profile)
          let needsAccess = decision == .missingName && self.wifi?.needsAuthorization == true
          self.report(needsAccess ? .needsAccess : .decision(decision), for: summary.id)
          guard decision == .allowed else {
            self.matchingNetworks.remove(summary.id)
            continue
          }
          // Manual eject stays effective until the rule stops matching.
          guard self.matchingNetworks.insert(summary.id).inserted,
            self.mounts[summary.id] == nil, self.working[summary.id] == nil
          else { continue }
          self.mount(summary, interactive: false)
        } catch is CancellationError {
          return
        } catch {
          guard !Task.isCancelled else { return }
          self.report(.unreadable, for: summary.id)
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

enum RuleNotice: Equatable {
  case decision(MountDecision), needsAccess, unreadable

  var caption: String {
    switch self {
    case .unreadable: L("Não foi possível verificar a regra")
    case .needsAccess: L("Permita identificar o Wi-Fi ao editar a conexão")
    case .decision(.allowed): L("Montagem automática em pausa até a rede mudar")
    case .decision(.manual): L("Montagem manual")
    case .decision(.unavailable): L("Aguardando uma rede estável")
    case .decision(.ambiguous): L("Aguardando uma interface de rede definida")
    case .decision(.wireless): L("Aguardando Wi-Fi")
    case .decision(.ethernet): L("Aguardando Ethernet")
    case .decision(.standard): L("Aguardando rede sem restrição de dados")
    case .decision(.vpn): L("Aguardando VPN do sistema")
    case .decision(.missingName): L("Nome do Wi-Fi indisponível")
    case .decision(.otherNetwork): L("Aguardando o Wi-Fi configurado")
    }
  }
}

extension Profile {
  var automaticTrigger: String {
    let named = L("Rede Wi-Fi configurada")
    switch networkRule {
    case .vpn: return wifiRequired ? L("VPN do sistema") + " + " + named : L("VPN do sistema")
    case .standard:
      return wifiRequired
        ? L("Sem restrição de dados") + " + " + named : L("Sem restrição de dados")
    case .ethernet: return "Ethernet"
    case .wireless, nil: return wifiRequired ? named : "Wi-Fi"
    }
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
