import Foundation

/// Finder can ask for badges before the host is ready, or keep windows open
/// across a reconnect. Remember paths only, never marks from a previous host.
@MainActor package final class PendingIndicators {
  private final class Slot {
    var window = IndicatorWindow()
    var expiry: Task<Void, Never>?
    var deadline: ContinuousClock.Instant?
    var expired: Bool { deadline.map { .now >= $0 } ?? false }
    deinit { expiry?.cancel() }
  }

  private let lifetime: Duration
  private var slots: [Data: Slot] = [:]
  private var order: [Data] = []
  private static let limit = 4

  package init(lifetime: Duration = .seconds(15)) {
    self.lifetime = lifetime
  }

  package var count: Int { slots.count }
  package var expiring: Int { slots.values.count { $0.expiry != nil } }

  private func slot(_ key: Data) -> Slot {
    if let current = slots[key], !current.expired {
      if order.last != key {
        order.removeAll { $0 == key }
        order.append(key)
      }
      return current
    }
    // An observation arriving before the timer runs must not inherit
    // paths that expired while the main actor was busy or asleep.
    if slots[key] != nil { _ = take(key) }
    if slots.count >= Self.limit {
      // Favor open windows over requests with no observation.
      let victim = order.first { slots[$0]?.expired == true }
        ?? order.first { slots[$0]?.window.observing == false } ?? order[0]
      _ = take(victim)
    }
    let created = Slot()
    slots[key] = created
    order.append(key)
    return created
  }

  private func updateExpiry(_ value: Slot, for key: Data) {
    if value.window.observing {
      value.expiry?.cancel()
      value.expiry = nil
      value.deadline = nil
    } else if value.window.count == 0 {
      _ = take(key)
    } else if value.expiry == nil {
      // Only unobserved paths need one bounded wakeup. No polling.
      let deadline = ContinuousClock.now.advanced(by: lifetime)
      value.deadline = deadline
      value.expiry = Task { @MainActor [weak self, weak value] in
        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
        guard let self, let value, slots[key] === value, value.deadline == deadline,
          !value.window.observing
        else { return }
        _ = take(key)
      }
    }
  }

  package func enter(_ key: Data, path: String) {
    guard path.isEmpty || VisibleItems.valid(path) else { return }
    let value = slot(key)
    value.window.enter(path)
    updateExpiry(value, for: key)
  }

  package func request(_ key: Data, path: String) {
    if slots[key] == nil && !VisibleItems.valid(path) { return }
    if slots[key] == nil && slots.count == Self.limit
      && slots.values.allSatisfy({ $0.window.observing })
    {
      return
    }
    let value = slot(key)
    _ = value.window.request(path)
    updateExpiry(value, for: key)
  }

  package func leave(_ key: Data, path: String) {
    guard let value = slots[key] else { return }
    value.window.leave(path)
    updateExpiry(value, for: key)
  }

  package func disconnected(_ key: Data, window: IndicatorWindow) {
    guard window.observing else { return }
    let value = slot(key)
    value.window = window
    _ = value.window.reset()
    updateExpiry(value, for: key)
  }

  package func take(_ key: Data) -> IndicatorWindow? {
    guard let value = slots.removeValue(forKey: key) else { return nil }
    order.removeAll { $0 == key }
    value.expiry?.cancel()
    return value.expired ? nil : value.window
  }

  #if DEBUG
    package func waitForExpiry(_ key: Data) async {
      await slots[key]?.expiry?.value
    }
  #endif
}
