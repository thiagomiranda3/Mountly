import Foundation

/// One verified, unlinked file for an immediate dated WebDAVFS reopen.
/// Owned by the delivery lock. Hits never extend the deadline. The one
/// delayed release can carry over to a replacement without retaining a file.
struct NativeS3Replay: Sendable {
  static let lifetime: Duration = .seconds(1)
  private(set) var held: NativeReadStage?
  private var until: ContinuousClock.Instant?
  private var pending = false

  mutating func offer(_ stage: NativeReadStage, now: ContinuousClock.Instant = .now)
    -> ContinuousClock.Instant?
  {
    guard stage.revision != nil else { return nil }
    held = stage
    until = now + Self.lifetime
    guard !pending else { return nil }
    pending = true
    return until
  }

  mutating func invalidate() {
    held = nil
    until = nil
  }

  mutating func expire(now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
    if let until, now < until { return until }
    invalidate()
    pending = false
    return nil
  }

  func match(
    _ path: String, entry: Entry, revision: S3ReadRevision,
    session: UInt64, digest: Data, now: ContinuousClock.Instant = .now
  ) -> NativeReadStage? {
    guard let until, now < until, let held, held.revision == revision,
      held.covers(path, entry: entry, range: 0..<entry.size, session: session),
      held.digest == digest
    else { return nil }
    return held
  }
}
