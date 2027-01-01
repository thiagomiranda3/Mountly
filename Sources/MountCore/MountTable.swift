import Foundation

/// A bounded kernel snapshot. Never stat or enumerate a network mount to
/// decide whether an old Workspace notification still applies.
enum MountTable {
  static func entries() throws -> [statfs] {
    let unavailable = POSIXError(.EAGAIN)
    let n = getfsstat(nil, 0, MNT_NOWAIT)
    // Even a Mac without external disks has a root file system. An empty
    // response cannot prove the absence of a volume.
    guard n > 0, n <= 8192 else { throw unavailable }
    var entries = Array(repeating: statfs(), count: Int(n) + 8)
    let count = entries.withUnsafeMutableBytes {
      getfsstat($0.bindMemory(to: statfs.self).baseAddress, Int32($0.count), MNT_NOWAIT)
    }
    // A full buffer could be truncated. It cannot establish absence.
    guard count > 0, count < entries.count else { throw unavailable }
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

  /// Foundation's standardizedFileURL can call stat to decide whether
  /// to drop /private. On an unresponsive volume that can stall the menu
  /// or the check that precedes diskutil. Only accept unambiguous paths
  /// here. Never traverse a symlink or resolve a parent component.
  static func localPath(_ point: URL) -> String? {
    guard point.isFileURL, point.user == nil, point.password == nil, point.port == nil,
      point.query == nil, point.fragment == nil
    else { return nil }
    let host = point.host(percentEncoded: true) ?? ""
    guard host.isEmpty || host.lowercased() == "localhost" else { return nil }
    let path = point.path
    guard path.hasPrefix("/"), path.utf8.count < MAXPATHLEN,
      !path.utf8.contains(0),
      !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
      var decoded = point.path(percentEncoded: true).removingPercentEncoding
    else { return nil }
    if decoded.count > 1 && decoded.hasSuffix("/") { decoded.removeLast() }
    // URL.path can preserve escaped separators and NUL as literal text.
    guard path.utf8.elementsEqual(decoded.utf8), !path.contains("//") else { return nil }
    return comparable(path)
  }

  static func identity(_ fs: statfs) -> Volume {
    let source = withUnsafeBytes(of: fs.f_mntfromname) {
      String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    let kind = withUnsafeBytes(of: fs.f_fstypename) {
      String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    return Volume(
      first: fs.f_fsid.val.0, second: fs.f_fsid.val.1, owner: fs.f_owner, kind: kind,
      source: source, flags: fs.f_flags & UInt32(MNT_RDONLY | MNT_NOEXEC | MNT_NOSUID | MNT_NODEV)
    )
  }

  static func volume(at point: URL) throws -> Volume? {
    guard let expected = localPath(point) else { throw POSIXError(.EINVAL) }
    var result: Volume?
    for fs in try entries() {
      let found = withUnsafeBytes(of: fs.f_mntonname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      guard comparable(found) == expected else { continue }
      guard result == nil else { throw POSIXError(.EBUSY) }
      result = identity(fs)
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
