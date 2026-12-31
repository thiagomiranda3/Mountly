import CMount
import Foundation

package enum CloudCopyPhase: Sendable, Equatable {
  case queued
  case preparing
  case sending(Int64, Int64)
  case awaitingReceipt
  case verifying(Int64, Int64)
  case checkingVersion
}

/// Each full part is a multiple of both 320 KiB (OneDrive) and
/// 256 KiB (Drive). Grow from 5 to 10 MiB only after two
/// acknowledged parts at ≥5 MiB/s. A slowdown returns immediately to 5 MiB.
struct CloudPartSize {
  static let base: Int64 = 5 << 20
  private var fast = 0
  var bytes: Int64 { fast == 2 ? 2 * Self.base : Self.base }

  mutating func accepted(in elapsed: Duration) {
    let limit = Duration.seconds(bytes / Self.base)
    fast = elapsed > .zero && elapsed <= limit ? min(2, fast + 1) : 0
  }
}

/// Owned by a single synchronous copy job. libcurl runs both callbacks on
/// that job's thread. Only the value passed to the UI crosses a queue.
final class CloudCopyProgress {
  typealias Phase = CloudCopyPhase
  private let size: Int64
  private let emit: @Sendable (Phase) -> Void
  private var next: ContinuousClock.Instant?
  private var published: Int64 = -1
  private var sent: Int64 = -1
  private var received: Int64 = 0
  private var reading = false

  init(size: Int64, emit: @escaping @Sendable (Phase) -> Void) {
    self.size = size
    self.emit = emit
  }

  // A transport must retain this meter through channel_run and unregister
  // the callback before releasing the meter or reusing the channel.
  func reportUpload(on channel: OpaquePointer, from offset: Int64) {
    sending(offset)
    channel_progress(
      channel,
      { context, sent in
        guard let context else { return }
        Unmanaged<CloudCopyProgress>.fromOpaque(context).takeUnretainedValue().sending(sent)
      }, Unmanaged.passUnretained(self).toOpaque())
  }

  // The C upload callback reports an absolute position across all parts.
  // Do not count a byte twice or announce success before the receipt.
  func sending(_ position: Int64, at now: ContinuousClock.Instant = .now) {
    // A burst may be followed by a long pause. libcurl can repeat the
    // same position while waiting. Flush it once the next UI slot opens.
    guard !reading, position >= sent, position > published, position <= size else { return }
    sent = position
    if position == size {
      published = position
      emit(.awaitingReceipt)
    } else if mayUpdate(now) {
      published = position
      emit(.sending(position, size))
    }
  }

  func startReading(at now: ContinuousClock.Instant = .now) {
    guard !reading else { return }
    reading = true
    published = 0
    next = now.advanced(by: .milliseconds(100))
    emit(size > 0 ? .verifying(0, size) : .checkingVersion)
  }

  // Streaming reads supply lengths, unlike the absolute upload callback.
  func readBytes(_ count: Int, at now: ContinuousClock.Instant = .now) {
    guard reading, count >= 0, count <= size - received else { return }
    received += Int64(count)
    guard received > published else { return }
    if received == size {
      published = received
      emit(.checkingVersion)
    } else if mayUpdate(now) {
      published = received
      emit(.verifying(received, size))
    }
  }

  private func mayUpdate(_ now: ContinuousClock.Instant) -> Bool {
    if let next, now < next { return false }
    next = now.advanced(by: .milliseconds(100))
    return true
  }
}
