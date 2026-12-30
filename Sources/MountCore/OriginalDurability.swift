import Foundation

/// Only private, reproducible copies of sealed originals. Keep fsync on every
/// file before rename and on each changed target directory. On local APFS,
/// F_FULLFSYNC on the same device also commits those earlier fsyncs (fcntl(2)).
/// No completed tree can leave the workspace until the last group succeeds.
struct OriginalDurability {
  private let group: FolderCopy?
  private var count = 0
  private var bytes: Int64 = 0

  #if DEBUG
    @TaskLocal static var beforeSync: (@Sendable (Int) throws -> Void)?
  #endif

  static func localAPFS(_ fd: Int32) -> Bool {
    var fs = statfs()
    guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
    return withUnsafeBytes(of: fs.f_fstypename) {
      $0.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8)
    }
  }

  init(batch: FolderCopy, files: Int) throws {
    // Probe once before writing anything. This also covers a previous run
    // interrupted after recording its receipts but before the next flush.
    if files > 1, Self.localAPFS(batch.rootDescriptor), try batch.syncOriginals() {
      group = batch
    } else {
      group = nil
    }
  }

  func write(_ fd: Int32) throws {
    if group == nil {
      try RecoverySync.commit(fd)
    } else {
      try RecoverySync.submit(fd)
    }
  }

  mutating func recorded(bytes size: Int64) throws {
    guard group != nil else { return }
    count += 1
    bytes += size
    if count >= 32 || bytes >= 8 << 20 { try finish() }
  }

  mutating func finish() throws {
    guard count > 0, let group else { return }
    #if DEBUG
      try Self.beforeSync?(count)
    #endif
    // Never downgrade an active group to ordinary fsync after a failure.
    guard try group.syncOriginals() else { throw POSIXError(.EIO) }
    count = 0
    bytes = 0
  }
}
