import Foundation

package enum MountNetwork: String, CaseIterable, Codable, Sendable {
  case wireless, ethernet, standard, vpn
}

/// Can be shown outside the profile editor without retaining the network
/// name, credentials or even the full profile.
package enum MountDecision: Equatable, Sendable {
  case manual, allowed, unavailable, ambiguous
  case wireless, ethernet, standard, vpn
  case missingName, otherNetwork
}

package struct NetworkConditions: Sendable {
  package let wireless, ethernet, standard, vpn: Bool
  package let ssid: String?
  package init(wireless: Bool, ethernet: Bool, standard: Bool, ssid: String?, vpn: Bool = false) {
    self.wireless = wireless
    self.ethernet = ethernet
    self.standard = standard
    self.ssid = ssid
    self.vpn = vpn
  }
}

extension Profile {
  package var conditionalMount: Bool { auto && (wifiRequired || networkRule != nil) }

  package func allowsAutomaticMount(_ conditions: NetworkConditions?) -> Bool {
    automaticMountDecision(conditions) == .allowed
  }

  package func automaticMountDecision(_ conditions: NetworkConditions?) -> MountDecision {
    guard auto else { return .manual }
    guard conditionalMount else { return .allowed }
    guard let conditions else { return .unavailable }
    guard conditions.wireless != conditions.ethernet else { return .ambiguous }
    if wifiRequired {
      guard conditions.wireless else { return .wireless }
      guard let ssid = conditions.ssid, !ssid.isEmpty else { return .missingName }
      guard matchesWiFi(ssid) else { return .otherNetwork }
    }
    switch networkRule {
    case .wireless: return conditions.wireless ? .allowed : .wireless
    case .ethernet: return conditions.ethernet ? .allowed : .ethernet
    case .vpn: return conditions.vpn ? .allowed : .vpn
    case .standard: return conditions.standard ? .allowed : .standard
    case nil: return .allowed
    }
  }
}
