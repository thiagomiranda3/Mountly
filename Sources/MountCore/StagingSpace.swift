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

  final class Reservation: Sendable {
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

  static func localAPFS(_ fd: Int32) -> Bool {
    var fs = statfs()
    guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
    return withUnsafeBytes(of: fs.f_fstypename) {
      $0.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8)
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
    let grant: Reservation
    if let space = try admit(fd, minimum: bytes) {
      grant = space
    } else {
      // Closing an unlinked APFS snapshot can precede the update to
      // f_bavail. Give this local copy one more admission check, off the
      // main thread and outside the ledger lock. No allocation, write or
      // transfer may have started on this descriptor yet.
      guard !Thread.isMainThread, localAPFS(fd) else { throw full }
      try Task.checkCancellation()
      usleep(2_000)
      grant = try reserve(fd, minimum: bytes)
    }
    defer { withExtendedLifetime(grant) {} }
    try Task.checkCancellation()
    try transfer()
    try check(fd)
  }

  static func check(_ fd: Int32) throws {
    _ = try available(fd)
  }

  /// An external helper creates its own files in a pinned folder. It
  /// cannot use a preallocated descriptor. Charge its entire expected
  /// output to this volume until the operation finishes.
  static func holdDirectory(_ fd: Int32, bytes: Int64) throws -> Reservation {
    var info = stat()
    guard bytes > 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw full }
    let device = info.st_dev
    let amount = UInt64(bytes)
    try pending.withLock { ledger in
      try Task.checkCancellation()
      let room = try available(fd)
      let held = ledger[device] ?? 0
      guard held <= room, amount <= room - held else { throw full }
      ledger[device] = held + amount
    }
    return Reservation(capacity: bytes, device: device, debit: amount)
  }

  /// A stream can request a larger window to amortize the filesystem calls.
  /// Shrink the last window to the remaining free blocks when space is tight.
  /// A WebDAVFS download can also populate a separate local file. Charge
  /// its expected bytes against concurrent admissions until delivery ends.
  static func reserve(
    _ fd: Int32, minimum: Int64, preferred: Int64 = 0, companion: Int64 = 0, keepingFree: Int64 = 0
  ) throws -> Reservation {
    guard
      let grant = try admit(
        fd, minimum: minimum, preferred: preferred, companion: companion, keepingFree: keepingFree)
    else { throw full }
    return grant
  }

  // Only a shortage observed *before* preallocation can return nil.
  // A failed F_PREALLOCATE can have side effects. Never retry it.
  private static func admit(
    _ fd: Int32, minimum: Int64, preferred: Int64 = 0, companion: Int64 = 0, keepingFree: Int64 = 0
  ) throws -> Reservation? {
    var info = stat()
    guard minimum >= 0, companion >= 0, keepingFree >= 0, fstat(fd, &info) == 0,
      info.st_mode & S_IFMT == S_IFREG
    else { throw full }
    let device = info.st_dev
    let space = try pending.withLock { ledger -> (Int64, UInt64)? in
      try Task.checkCancellation()
      let before = try available(fd)
      let held = ledger[device] ?? 0
      let extra = UInt64(companion)
      let floor = UInt64(max(0, keepingFree - Int64(margin)))
      guard held <= before, extra <= before - held, floor <= before - held - extra,
        UInt64(minimum) <= before - held - extra - floor
      else { return nil }
      let room = before - held - extra - floor
      let bytes = min(max(preferred, minimum), Int64(clamping: room))
      let amount = UInt64(bytes)
      if amount == 0 {
        if extra != 0 { ledger[device] = held + extra }
        return (0, extra)
      }
      var request = fstore_t()
      request.fst_flags = UInt32(F_ALLOCATEALL)
      request.fst_posmode = F_PEOFPOSMODE
      request.fst_length = bytes
      if fcntl(fd, F_PREALLOCATE, &request) == 0 {
        let after = try available(fd)
        guard after >= held + extra + floor else { throw full }
        if request.fst_bytesalloc >= bytes, after <= before - amount {
          if extra != 0 { ledger[device] = held + extra }
          return (bytes, extra)
        }
      } else if ![ENOTSUP, EINVAL, ENOTTY, ENOSYS].contains(errno) {
        throw full
      }
      // Some filesystems do not support preallocation or report a delayed
      // balance. Do not let another Mountly writer spend those bytes.
      ledger[device] = held + amount + extra
      return (bytes, amount + extra)
    }
    guard let (bytes, debit) = space else { return nil }
    return Reservation(capacity: bytes, device: device, debit: debit)
  }
}
