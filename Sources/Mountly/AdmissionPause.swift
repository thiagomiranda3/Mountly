#if DEBUG
  import Foundation
  import MountCore

  /// Hold just one completed preflight. Ignore task cancellation while
  /// waiting, to model a disk driver that returns an obsolete result.
  @MainActor final class AdmissionPause {
    private var held: CheckedContinuation<Void, Never>?
    private var resumed = false

    init(_ uploads: AutomaticUploads, path: String) {
      uploads.afterPendingCheck = { [weak self] candidate in
        guard let self, !resumed, held == nil, candidate == path else { return }
        await withCheckedContinuation { held = $0 }
        resumed = true
      }
    }

    func wait() async throws {
      let deadline = ContinuousClock.now + .seconds(12)
      while held == nil && !resumed && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
      }
      guard held != nil else { throw Failure("Did not reach journal preflight") }
    }

    func release() {
      held?.resume()
      held = nil
    }

    func finish() async throws {
      release()
      let deadline = ContinuousClock.now + .seconds(5)
      while !resumed && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      guard resumed else { throw Failure("Journal preflight did not return") }
    }
  }
#endif
