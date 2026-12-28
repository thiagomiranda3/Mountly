import Foundation

/// Updated only by byte counters. Exclude time paused, and never count a
/// previously downloaded prefix as fresh traffic.
package struct TransferRate: Sendable {
  private var sample: (ContinuousClock.Instant, Int64)?
  package private(set) var bytesPerSecond: Double?
  package init() {}

  package mutating func observe(_ bytes: Int64, at now: ContinuousClock.Instant = .now) {
    guard let (start, prior) = sample, prior <= bytes, start <= now else {
      sample = (now, bytes)
      bytesPerSecond = nil
      return
    }
    let elapsed = (now - start).components
    let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    guard seconds >= 0.5 else { return }
    let speed = Double(bytes - prior) / seconds
    bytesPerSecond = speed > 0 ? bytesPerSecond.map { 0.65 * $0 + 0.35 * speed } ?? speed : nil
    sample = (now, bytes)
  }

  package func remaining(_ bytes: Int64) -> Duration? {
    guard bytes > 0, let speed = bytesPerSecond else { return nil }
    let seconds = (Double(bytes) / speed).rounded(.up)
    guard seconds <= 365 * 86_400 else { return nil }
    return .seconds(seconds)
  }
}
