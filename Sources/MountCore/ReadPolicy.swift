import Foundation
import IOKit.ps
import Synchronization

package enum VolumeMemory: Int, Codable, CaseIterable, Sendable {
  case automatic = -1
  case disabled = 0
  case quarter = 256
  case half = 512
  case one = 1024
  case two = 2048
  case four = 4096
  var bytes: Int { self == .automatic ? 4 << 20 : rawValue << 10 }
}

struct ReadPolicy: Sendable {
  let maximum: Int
  let adaptive: Bool
  let budget: Int
  let followsPower: Bool
  init(_ profile: Profile, blockKiB: Int) {
    adaptive = blockKiB == 0 && profile.usesLocalDisk && profile.bandwidth == 0
    budget = (profile.volumeMemory ?? .automatic).bytes
    maximum = min(
      budget, (adaptive ? 4096 : (blockKiB == 0 ? 512 : max(64, min(blockKiB, 4096)))) << 10)
    followsPower = profile.saveBattery == true
  }
  func ceiling(power: Bool, pressure: Bool, room: Int) -> Int {
    // Only the adaptive policy speculates less on battery. An explicit
    // window is still subject to the hard memory budgets.
    let conservative = adaptive && (pressure || (followsPower && power))
    return min(room, maximum, conservative ? 512 << 10 : maximum)
  }
  func allowsParallel(power: Bool) -> Bool {
    budget >= 2 * VersionWindow.block && !(followsPower && power)
  }
}

/// No timer, no work on the volume queues. Opted-in mounts share a single
/// listener, which is released with the last such Storage. The callback uses
/// no unretained pointer and is safe even if ejection overlaps notification.
final class PowerEvents: @unchecked Sendable {
  private struct Observer { weak var value: PowerEvents? }
  private static let shared = Mutex(Observer())
  static func observe() -> PowerEvents {
    shared.withLock { entry in
      if let monitor = entry.value { return monitor }
      let monitor = PowerEvents()
      entry.value = monitor
      return monitor
    }
  }
  private let reduced = Mutex(false)
  private var source: CFRunLoopSource?
  private var observer: NSObjectProtocol?
  var limited: Bool { reduced.withLock { $0 } }
  private init() {
    observer = NotificationCenter.default.addObserver(
      forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil
    ) { [weak self] _ in self?.refresh() }
    source = IOPSNotificationCreateRunLoopSource(
      { _ in
        let monitor = PowerEvents.shared.withLock { $0.value }
        monitor?.refresh()
      }, nil)?.takeRetainedValue()
    if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
    refresh()
  }
  private func refresh() {
    var battery = false
    if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
      let supply = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
    {
      battery = supply == kIOPSBatteryPowerValue
    }
    let saving = battery || ProcessInfo.processInfo.isLowPowerModeEnabled
    reduced.withLock { $0 = saving }
  }
  deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    if let source { CFRunLoopSourceInvalidate(source) }
  }
}
