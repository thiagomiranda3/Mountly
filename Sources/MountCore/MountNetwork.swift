import Foundation

package enum MountNetwork: String, CaseIterable, Codable, Sendable {
  case wireless, ethernet, standard, vpn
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
    guard auto else { return false }
    guard conditionalMount else { return true }
    guard let conditions, conditions.wireless != conditions.ethernet else { return false }
    if wifiRequired && (!conditions.wireless || !matchesWiFi(conditions.ssid)) { return false }
    switch networkRule {
    case .wireless: return conditions.wireless
    case .ethernet: return conditions.ethernet
    case .vpn: return conditions.vpn
    case .standard: return conditions.standard
    case nil: return wifiRequired
    }
  }
}
