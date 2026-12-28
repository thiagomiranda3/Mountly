import Foundation
import SystemConfiguration

/// A trigger, never a trust decision or proof of the route to a server.
/// Ask only about enabled VPN services. A utun interface alone is ambiguous.
@MainActor final class VPNMonitor {
  private let store: SCDynamicStore
  init?() {
    let keys = ["State:/Network/Service/[^/]+/(VPN|IPSec|PPP|IPv4|IPv6)",
                "Setup:/Network/Service/[^/]+/Interface"]
    guard let store = SCDynamicStoreCreate(nil, "Mountly.VPN" as CFString, { _, _, _ in
      Task { @MainActor in AppDelegate.manager?.scheduleNetworkRules() }
    }, nil), SCDynamicStoreSetNotificationKeys(store, nil, keys as CFArray),
      SCDynamicStoreSetDispatchQueue(store, .main)
    else { return nil }
    self.store = store
  }

  isolated deinit { SCDynamicStoreSetDispatchQueue(store, nil) }

  var connected: Bool {
    guard let preferences = SCPreferencesCreate(nil, "Mountly.VPN" as CFString, nil),
      let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService]
    else { return false }
    for service in services where SCNetworkServiceGetEnabled(service) {
      guard let interface = SCNetworkServiceGetInterface(service),
        let type = SCNetworkInterfaceGetInterfaceType(interface) as String?,
        let id = SCNetworkServiceGetServiceID(service)
      else { continue }
      let vpn = type == "VPN" || type == "IPSec"
        || (type == "PPP" && SCNetworkInterfaceGetInterface(interface).flatMap {
          SCNetworkInterfaceGetInterfaceType($0) as String?
        } == "L2TP")
      guard vpn, let connection = SCNetworkConnectionCreateWithServiceID(nil, id, nil, nil)
      else { continue }
      if SCNetworkConnectionGetStatus(connection) == .connected { return true }
    }
    return false
  }
}
