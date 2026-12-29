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

  struct Volume: Equatable, Sendable {
    let first: Int32
    let second: Int32
    let owner: uid_t
    let kind: String
    let source: String
    let flags: UInt32

    func webDAV(_ url: URL, readOnly: Bool) -> Bool {
      guard kind == "webdav", owner == geteuid(), readOnly == (flags & UInt32(MNT_RDONLY) != 0),
        let remote = URL(string: source), remote.scheme == url.scheme, remote.host == "127.0.0.1",
        remote.port == url.port, remote.path == url.path, remote.query == nil,
        remote.fragment == nil
      else { return false }
      return true
    }
  }

  static func contains(_ point: URL) throws -> Bool { try volume(at: point) != nil }

  // Kernel paths can use the physical data volume or the private temp
  // prefix. Normalization must not follow symlinks or probe other disks.
  static func comparable(_ path: String) -> String {
    var value = path
    let data = "/System/Volumes/Data"
    if value.hasPrefix(data + "/") { value.removeFirst(data.count) }
    if value.hasPrefix("/private/var/") || value.hasPrefix("/private/tmp/") {
      value.removeFirst("/private".count)
    }
    return value
  }

  static func volume(at point: URL) throws -> Volume? {
    let path = point.standardizedFileURL.path
    guard point.isFileURL, path.hasPrefix("/"), path.utf8.count < MAXPATHLEN else {
      throw POSIXError(.EINVAL)
    }
    let expected = comparable(path)
    var result: Volume?
    for fs in try entries() {
      let found = withUnsafeBytes(of: fs.f_mntonname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      guard comparable(found) == expected else { continue }
      guard result == nil else { throw POSIXError(.EBUSY) }
      let source = withUnsafeBytes(of: fs.f_mntfromname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      let kind = withUnsafeBytes(of: fs.f_fstypename) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      result = Volume(
        first: fs.f_fsid.val.0, second: fs.f_fsid.val.1, owner: fs.f_owner, kind: kind,
        source: source, flags: fs.f_flags & UInt32(MNT_RDONLY | MNT_NOEXEC | MNT_NOSUID | MNT_NODEV)
      )
    }
    return result
  }
}

extension Mount {
  @concurrent package static func isMounted(_ point: URL) async throws -> Bool {
    try Task.checkCancellation()
    return try MountTable.contains(point)
  }
}
