import Foundation
import Synchronization

/// Historical S3 downloads already require one request per range. Never split
/// a streaming current-version GET or increase the number of billable requests.
struct VersionWindow {
  static let block = 1 << 20
  private(set) var single: Duration?
  private(set) var backedOff = false

  func allowsPair(remaining: Int64, bandwidth: Int, memoryOK: Bool) -> Bool {
    guard !backedOff, memoryOK, bandwidth == 0, remaining >= 2 * Self.block,
      let single
    else { return false }
    return single >= .milliseconds(8)
  }

  mutating func observe(_ elapsed: Duration, paired: Bool) {
    if paired, let single {
      // Stop opening parallel ranges when two requests take almost as
      // long as doing the same work sequentially.
      if elapsed >= single * 1.8 { backedOff = true }
    } else {
      single = elapsed
    }
  }
}

/// Account for traffic on temporary handles and let the disk keep the
/// volume queue while a foreground read is in flight or just finished.
struct RangeTraffic {
  var requests = 0
  var bytes: Int64 = 0
  var active = 0
  private var foreground = 0
  private var last: ContinuousClock.Instant?

  mutating func beginRead() { foreground += 1 }
  mutating func endRead(now: ContinuousClock.Instant = .now) {
    foreground -= 1
    last = now
  }

  func needsQueue(now: ContinuousClock.Instant = .now) -> Bool {
    foreground > 0 || last.map { now - $0 < .milliseconds(300) } == true
  }
}

final class VersionLane: @unchecked Sendable {
  private let permit: AuxiliaryRead
  private let remote: Remote
  private let queue = DispatchQueue(label: "Mountly.version", qos: .utility)

  init?(account: Account, health: TransportHealth) {
    let p = account.profile
    guard p.kind == .s3, let permit = AuxiliaryRead(p) else { return nil }
    self.permit = permit
    remote = Remote(account, health: health)
  }

  func read(_ version: S3Revision, offset: Int64, count: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        continuation.resume(
          with: Result { try remote.versionData(version, offset: offset, count: count) })
      }
    }
  }
}
