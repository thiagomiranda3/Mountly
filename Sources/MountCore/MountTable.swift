import Foundation

/// A bounded kernel snapshot. Never stat or enumerate a network mount to
/// decide whether an old Workspace notification still applies.
enum MountTable {
  static func entries() throws -> [statfs] {
    let unavailable = POSIXError(.EAGAIN)
    let n = getfsstat(nil, 0, MNT_NOWAIT)
    guard n >= 0, n <= 8192 else { throw unavailable }
    var entries = Array(repeating: statfs(), count: Int(n) + 8)
    let count = entries.withUnsafeMutableBytes {
      getfsstat($0.bindMemory(to: statfs.self).baseAddress, Int32($0.count), MNT_NOWAIT)
    }
    // A full buffer could be truncated. It cannot establish absence.
    guard count >= 0, count < entries.count else { throw unavailable }
    entries.removeLast(entries.count - Int(count))
    return entries
  }

  static func contains(_ point: URL) throws -> Bool {
    let path = point.standardizedFileURL.path
    guard point.isFileURL, path.hasPrefix("/"), path.utf8.count < MAXPATHLEN else {
      throw POSIXError(.EINVAL)
    }
    for fs in try entries() {
      let found = withUnsafeBytes(of: fs.f_mntonname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      if found == path || found == "/System/Volumes/Data" + path { return true }
    }
    return false
  }
}

extension Mount {
  @concurrent package static func isMounted(_ point: URL) async throws -> Bool {
    try Task.checkCancellation()
    return try MountTable.contains(point)
  }
}
