import Foundation
import Synchronization

/// Temporary files on a volume compete for the same free blocks. Serialize
/// admission, never the actual copy. Native preallocation makes the charge
/// visible to other processes. Otherwise account for it until the writer
/// closes or advances to its next window.
enum StagingSpace {
  static var full: Failure { Failure(L("Espaço insuficiente no Mac."), 507) }
  private static let pending = Mutex([dev_t: UInt64]())
  static let margin = 64 << 20

  final class Reservation {
    let capacity: Int64
    private let device: dev_t
    private let debit: UInt64

    fileprivate init(capacity: Int64, device: dev_t, debit: UInt64) {
      self.capacity = capacity
      self.device = device
      self.debit = debit
    }

    deinit {
      guard debit > 0 else { return }
      pending.withLock { ledger in
        let held = ledger[device, default: 0]
        ledger[device] = held > debit ? held - debit : nil
      }
    }
  }

  private static func available(_ fd: Int32) throws -> UInt64 {
    var fs = statfs()
    guard fstatfs(fd, &fs) == 0, fs.f_bsize > 0, fs.f_bavail > 0 else { throw full }
    let (bytes, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
    guard !overflow, bytes >= UInt64(margin) else { throw full }
    return bytes - UInt64(margin)
  }

  static func copy(_ fd: Int32, bytes: Int64, _ transfer: () throws -> Void) throws {
    var info = stat()
    guard bytes >= 0, fstat(fd, &info) == 0, info.st_size == 0, info.st_nlink == 0,
      info.st_mode & S_IFMT == S_IFREG
    else { throw full }
    let grant = try reserve(fd, minimum: bytes)
    defer { withExtendedLifetime(grant) {} }
    try Task.checkCancellation()
    try transfer()
    try check(fd)
  }

  static func check(_ fd: Int32) throws {
    _ = try available(fd)
  }

  /// A stream can request a larger window to amortize the filesystem calls.
  /// Shrink the last window to the remaining free blocks when space is tight.
  static func reserve(_ fd: Int32, minimum: Int64, preferred: Int64 = 0) throws -> Reservation {
    var info = stat()
    guard minimum >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw full }
    let device = info.st_dev
    let (bytes, debit) = try pending.withLock { ledger -> (Int64, UInt64) in
      try Task.checkCancellation()
      let before = try available(fd)
      let held = ledger[device] ?? 0
      guard held <= before, UInt64(minimum) <= before - held else { throw full }
      let room = before - held
      let bytes = min(max(preferred, minimum), Int64(clamping: room))
      let amount = UInt64(bytes)
      if amount == 0 { return (0, 0) }
      var request = fstore_t()
      request.fst_flags = UInt32(F_ALLOCATEALL)
      request.fst_posmode = F_PEOFPOSMODE
      request.fst_length = bytes
      if fcntl(fd, F_PREALLOCATE, &request) == 0 {
        let after = try available(fd)
        guard after >= held else { throw full }
        if request.fst_bytesalloc >= bytes, after <= before - amount { return (bytes, 0) }
      } else if ![ENOTSUP, EINVAL, ENOTTY, ENOSYS].contains(errno) {
        throw full
      }
      // Some filesystems do not support preallocation or report a delayed
      // balance. Do not let another Mountly writer spend those bytes.
      ledger[device] = held + amount
      return (bytes, amount)
    }
    return Reservation(capacity: bytes, device: device, debit: debit)
  }
}
