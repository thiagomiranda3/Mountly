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

/// Snapshot of the jobs currently listed for a volume. No polling when idle.
/// Never extrapolate a paused job, an unknown size or a stale measurement.
package struct VolumeProgress {
  package private(set) var count = 0
  package private(set) var completed: Int64? = 0
  package private(set) var total: Int64? = 0
  package private(set) var bytesPerSecond = 0.0
  private var longest = Duration.zero
  private var predictable = true
  package var remaining: Duration? { predictable && longest > .zero ? longest : nil }
  package init() {}

  private static func add(_ bytes: Int64, to value: Int64?) -> Int64? {
    guard let value, bytes >= 0, bytes <= Int64.max - value else { return nil }
    return value + bytes
  }

  package mutating func include(
    _ rate: TransferRate, done: Int64, size: Int64, active: Bool = true,
    at now: ContinuousClock.Instant = .now
  ) {
    count += 1
    completed = Self.add(done, to: completed)
    total = size > 0 && done >= 0 && size >= done ? Self.add(size, to: total) : nil
    guard active, done >= 0, done < size, rate.recent(at: now),
      let speed = rate.bytesPerSecond
    else {
      predictable = false
      return
    }
    bytesPerSecond += speed
    guard let time = rate.remaining(size - done) else {
      predictable = false
      return
    }
    longest = max(longest, time)
  }
}

extension TransferRate {
  fileprivate func recent(at now: ContinuousClock.Instant) -> Bool {
    guard let (last, _) = sample else { return false }
    return now >= last && now - last <= .seconds(3)
  }
}
