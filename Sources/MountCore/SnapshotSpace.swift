import Foundation
import Synchronization

/// Temporary files on a volume compete for the same free blocks. Serialize
/// admission, never the actual copy. Native preallocation makes the charge
/// visible to other processes. Otherwise account for it until the copy ends.
enum SnapshotSpace {
  static var full: Failure { Failure(L("Espaço insuficiente no Mac."), 507) }
  private static let pending = Mutex([dev_t: UInt64]())
  private static let reserve: UInt64 = 64 << 20

  private static func available(_ fd: Int32) throws -> UInt64 {
    var fs = statfs()
    guard fstatfs(fd, &fs) == 0, fs.f_bsize > 0, fs.f_bavail > 0 else { throw full }
    let (bytes, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
    guard !overflow, bytes >= reserve else { throw full }
    return bytes - reserve
  }

  static func copy(_ fd: Int32, bytes: Int64, _ transfer: () throws -> Void) throws {
    var info = stat()
    guard bytes >= 0, fstat(fd, &info) == 0, info.st_size == 0, info.st_nlink == 0,
      info.st_mode & S_IFMT == S_IFREG
    else { throw full }
    let device = info.st_dev
    let amount = UInt64(bytes)
    let debit = try pending.withLock { ledger -> UInt64 in
      try Task.checkCancellation()
      let before = try available(fd)
      let held = ledger[device] ?? 0
      guard held <= before, amount <= before - held else { throw full }
      if amount == 0 { return 0 }
      var request = fstore_t()
      request.fst_flags = UInt32(F_ALLOCATEALL)
      request.fst_posmode = F_PEOFPOSMODE
      request.fst_length = bytes
      if fcntl(fd, F_PREALLOCATE, &request) == 0 {
        let after = try available(fd)
        guard after >= held else { throw full }
        if request.fst_bytesalloc >= bytes, after <= before - amount { return 0 }
      } else if ![ENOTSUP, EINVAL, ENOTTY, ENOSYS].contains(errno) {
        throw full
      }
      // Some filesystems do not support preallocation or report a delayed
      // balance. Do not let another Mountly writer spend those bytes.
      ledger[device] = held + amount
      return amount
    }
    defer {
      if debit > 0 {
        pending.withLock { ledger in
          let held = ledger[device, default: 0]
          ledger[device] = held > debit ? held - debit : nil
        }
      }
    }
    try Task.checkCancellation()
    try transfer()
    _ = try available(fd)
  }
}
