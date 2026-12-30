import CryptoKit
import Foundation

/// A short-lived reference to one directory. Never keep an external volume
/// open between cache operations. All child operations use the descriptor.
struct CacheDirectory {
  private let handle: FileHandle
  let node: CopyNode
  var fd: Int32 { handle.fileDescriptor }

  init?(_ url: URL, matching expected: CopyNode? = nil, strict: Bool = false, owned: Bool = true) {
    let links = strict ? O_NOFOLLOW_ANY : O_NOFOLLOW
    let opened = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NONBLOCK | links)
    guard opened >= 0 else { return nil }
    handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
    var info = stat()
    guard fstat(opened, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
    if owned && (info.st_uid != geteuid() || (strict && info.st_mode & 0o077 != 0)) {
      return nil
    }
    node = CopyNode(info)
    if let expected, node != expected { return nil }
    if strict || expected == nil {
      var fs = statfs()
      guard fstatfs(opened, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
    }
  }

  static func validKey(_ key: String) -> Bool {
    key.utf8.count == 64
      && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  func scan(_ receive: (String, Int) -> Void) -> Bool {
    let opened = openat(fd, ".", O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NONBLOCK)
    guard opened >= 0 else { return false }
    guard let stream = fdopendir(opened) else {
      close(opened)
      return false
    }
    defer { closedir(stream) }
    while true {
      errno = 0
      guard let row = readdir(stream) else { return errno == 0 }
      guard row.pointee.d_namlen == 64 else { continue }
      let name = withUnsafeBytes(of: &row.pointee.d_name) {
        String(decoding: $0.prefix(64), as: UTF8.self)
      }
      guard Self.validKey(name), let stamp = try? CopyStamp(at: name, in: fd),
        stamp.node.device == node.device,
        (4096...((16 << 20) + 32)).contains(stamp.modified.bytes)
      else { continue }
      receive(name, Int(stamp.modified.bytes))
    }
  }

  func missing(_ key: String) -> Bool {
    var info = stat()
    return fstatat(fd, key, &info, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT
  }

  func hasRoom(for bytes: Int, reserve: Int64) -> Bool {
    if reserve <= 0 { return true }
    var fs = statfs()
    guard fstatfs(fd, &fs) == 0, fs.f_bsize > 0, fs.f_bavail > 0 else { return false }
    let block = UInt64(fs.f_bsize)
    let free = UInt64(fs.f_bavail)
    let needed = (UInt64(bytes) + block - 1) / block
    return free >= needed && free - needed >= (UInt64(reserve) + block - 1) / block
  }

  private static func checksum(_ data: Data, _ key: String) -> SHA256.Digest {
    var hash = SHA256()
    hash.update(data: Data(key.utf8))
    hash.update(data: data)
    return hash.finalize()
  }

  func read(_ key: String, count: Int) -> (data: Data, stamp: CopyStamp)? {
    guard (0...(16 << 20)).contains(count) else { return nil }
    let opened = openat(fd, key, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard opened >= 0 else { return nil }
    let input = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
    defer { try? input.close() }
    guard let stamp = try? CopyStamp(opened), stamp.modified.bytes == count + 32,
      stamp.node.device == node.device,
      let encoded = try? input.readChunk(upToCount: count + 32), encoded.count == count + 32
    else { return nil }
    let bytes = encoded.prefix(count)
    guard encoded.suffix(32).elementsEqual(Self.checksum(bytes, key)),
      (try? CopyStamp(opened)) == stamp
    else { return nil }
    return (bytes, stamp)
  }

  /// The name is derived from the object version and range. An existing
  /// slot is immutable. Even a damaged or unrelated occupant must survive.
  func insert(_ data: Data, key: String) -> CopyStamp? {
    let stage = ".staging-" + UUID().uuidString
    let opened = openat(fd, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard opened >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
    var published = false
    defer {
      if !published, let own = try? CopyStamp(opened) { try? own.remove(stage, in: fd) }
      try? file.close()
    }
    do {
      // No second block-sized allocation just to append 32 checksum bytes.
      try file.write(contentsOf: data)
      try file.write(contentsOf: Data(Self.checksum(data, key)))
      let stamp = try CopyStamp(opened)
      guard stamp.modified.bytes == data.count + 32, stamp.node.device == node.device,
        try CopyStamp(at: stage, in: fd) == stamp,
        renameatx_np(fd, stage, fd, key, UInt32(RENAME_EXCL)) == 0
      else { return nil }
      published = true
      let current = try CopyStamp(opened)
      guard current.node == stamp.node, current.modified == stamp.modified,
        try CopyStamp(at: key, in: fd) == current
      else { return nil }
      return current
    } catch { return nil }
  }

  /// A filename is never enough evidence to delete a file. A cold record
  /// or changed inode needs a fresh checksum, including for legacy blocks.
  func remove(_ key: String, size: Int, confirmed: CopyStamp?) -> Bool {
    guard let current = try? CopyStamp(at: key, in: fd),
      confirmed == current || read(key, count: size - 32)?.stamp == current
    else { return true }  // Forget unrecognized data without touching it.
    do {
      try current.remove(key, in: fd)
      return true
    } catch { return missing(key) }
  }
}
