import Foundation

/// The optional larger writes use room that is already free. They never
/// evict a Finder range. A pair owns its reservation until both copies end.
final class CopyAllowance: Sendable {
  private let memory: ReadMemory
  private let owner: UUID?
  init?(memory: ReadMemory, owner: UUID, budget: Int, paired: Bool) {
    if !paired && !memory.reservePair(owner, budget: budget, unusedOnly: true) { return nil }
    self.memory = memory
    self.owner = paired ? nil : owner
  }
  var available: Bool { memory.permitsParallelRead }
  deinit { if let owner { memory.releasePair(owner) } }
}

/// Only a fast stream with three short consecutive samples can grow.
/// Keep the first response small and use hysteresis for variable latency.
struct CopyWindow {
  static let initial = 128 << 10
  static let large = 256 << 10
  private(set) var block = initial
  private var quick = 0

  mutating func observe(_ elapsed: Duration, available: Bool) {
    if !available || elapsed > .milliseconds(32) {
      quick = 0
      block = Self.initial
    } else if block == Self.initial {
      quick = elapsed <= .milliseconds(8) ? quick + 1 : 0
      if quick >= 3 { block = Self.large }
    }
  }
}
