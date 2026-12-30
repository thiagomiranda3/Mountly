import CMount
import Darwin
import Synchronization

/// Scope an advisory read lock to this operation even if a worker
/// duplicates the descriptor. The callback borrows the descriptor.
func withSharedReadLock<Result>(
  at path: String, _ read: (Int32) throws -> Result
) rethrows -> Result? {
  let fd = Darwin.open(path, O_RDONLY | O_SHLOCK | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
  guard fd >= 0 else { return nil }
  defer { claim_unlock_and_close(fd) }
  return try read(fd)
}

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

  func holdsDirectory(at path: String) -> Bool {
    descriptor.withLock { fd in
      var held = stat()
      var visible = stat()
      return fd >= 0 && fstat(fd, &held) == 0 && lstat(path, &visible) == 0
        && held.st_mode & S_IFMT == S_IFDIR && visible.st_mode & S_IFMT == S_IFDIR
        && held.st_dev == visible.st_dev && held.st_ino == visible.st_ino
    }
  }

  #if DEBUG
    func duplicateForTest() -> Int32 {
      descriptor.withLock { fd in fcntl(fd, F_DUPFD_CLOEXEC, 0) }
    }
  #endif
}
