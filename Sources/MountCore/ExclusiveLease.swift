import CMount
import Darwin
import Synchronization

/// O_EXLOCK belongs to the open file description. A duplicate may outlive
/// the owner. Unlock explicitly before closing, exactly once across copies.
final class ExclusiveLease: Sendable {
  private let descriptor: Mutex<Int32>
  init(_ fd: Int32) { descriptor = Mutex(fd) }
  func finish() {
    descriptor.withLock { fd in
      guard fd >= 0 else { return }
      claim_unlock_and_close(fd)
      fd = -1
    }
  }
  deinit { finish() }

  #if DEBUG
    func duplicateForTest() -> Int32 {
      descriptor.withLock { fd in fcntl(fd, F_DUPFD_CLOEXEC, 0) }
    }
  #endif
}
