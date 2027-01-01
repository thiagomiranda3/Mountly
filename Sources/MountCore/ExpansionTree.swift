import CryptoKit
import Foundation

/// Reconcile only the two private views. The public disk, server and
/// protected originals are outside both roots. Include hidden files, empty
/// directories, dot-underscore files and items put in the local Trash.
struct ExpansionTree {
  private let root: URL
  private let device: dev_t
  private let hfs: Bool
  private static var changed: Failure { DiskExpansion.damaged }

  private init(_ url: URL, owner: Bridge) throws {
    try Mount.checkOwner(owner, at: url)
    guard owner.edits != nil, let image = owner.image else { throw Self.changed }
    hfs = image.isHFS
    var volume = stat()
    var parent = stat()
    guard lstat(url.path, &volume) == 0, volume.st_mode & S_IFMT == S_IFDIR,
      lstat(url.deletingLastPathComponent().path, &parent) == 0,
      volume.st_dev != parent.st_dev, Mount.isImage(url, hfs: hfs)
    else { throw Self.changed }
    root = url
    device = volume.st_dev
  }

  private func item(_ file: URL) throws -> stat {
    var s = stat()
    guard lstat(file.path, &s) == 0, s.st_dev == device,
      s.st_mode & S_IFMT == S_IFDIR || (s.st_mode & S_IFMT == S_IFREG && (!hfs || s.st_nlink == 1))
    else { throw Self.changed }
    return s
  }

  private func contents(_ folder: URL) throws -> [String] {
    guard try item(folder).st_mode & S_IFMT == S_IFDIR else { throw Self.changed }
    // FileManager hides AppleDouble sidecars on exFAT, even when enumerating
    // hidden files. Walk the mounted directory itself so its raw metadata is
    // copied and verified, including sidecars for folders or deleted files.
    let names = try CheckedDirectory(folder, device: device).verified()
    return names.filter { name in
      // These two databases belong to the *volume*, not the logical files.
      // macOS regenerates them on attach. The saved image retains the old ones.
      folder != root || (name != ".fseventsd" && name != ".Spotlight-V100")
    }.sorted { left, right in
      // Creating the main exFAT entry can remove an orphan sidecar. Install
      // all backing entries first and their AppleDouble records last.
      if left.hasPrefix("._") != right.hasPrefix("._") { return right.hasPrefix("._") }
      return left.utf8.lexicographicallyPrecedes(right.utf8)
    }
  }

  // ACLs are not part of listxattr. Verify their canonical representation
  // on the remounted replacement too, even if the data fork was unchanged.
  private static func accessList(of file: URL) throws -> Data {
    guard let value = acl_get_link_np(file.path, ACL_TYPE_EXTENDED) else {
      if errno == ENOENT { return Data() }
      throw changed
    }
    defer { acl_free(UnsafeMutableRawPointer(value)) }
    let size = acl_size(value)
    guard (1...(1 << 20)).contains(size) else { throw changed }
    var bytes = Data(count: size)
    let used = bytes.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress, value, $0.count) }
    guard used == size else { throw changed }
    return bytes
  }

  // exFAT reports synthetic execute bits, even on ordinary text files.
  // Keep access private and do not turn a document into an executable.
  private static func convertedMode(_ item: stat) -> mode_t {
    item.st_mode & (item.st_mode & S_IFMT == S_IFDIR ? 0o700 : 0o600)
  }

  /// Traverse iteratively even when a user has created a deep hierarchy.
  /// Hash each path, kind, timestamps, byte stream and native attribute proof
  /// with explicit boundaries. A missed delete is just as fatal as a short copy.
  static func digest(_ url: URL, owner: Bridge, copy: Self? = nil) throws -> Data {
    let source = try Self(url, owner: owner)
    let converting = !source.hfs && copy?.hfs == true
    let native = source.hfs || converting
    var hash = SHA256()
    func integer(_ value: Int64) {
      withUnsafeBytes(of: value.bigEndian) { hash.update(bufferPointer: $0) }
    }
    func permissions(_ file: URL, _ s: stat) throws {
      let mode = converting ? s.st_mode & S_IFMT | convertedMode(s) : s.st_mode
      integer(Int64(mode))
      integer(Int64(s.st_uid))
      integer(Int64(s.st_gid))
      integer(Int64(s.st_flags))
      let acl = try accessList(of: file)
      integer(Int64(acl.count))
      hash.update(data: acl)
    }
    // During mirroring, accept only the quarantine addition already
    // permitted for native copies. Bind its exact bytes to the digest.
    // After remount no additions, changes or omissions are allowed.
    func attributes(_ original: URL, at dest: URL?) throws -> Data {
      let sidecar =
        !source.hfs && original != source.root && original.lastPathComponent.hasPrefix("._")
      if sidecar {
        // The legacy backing record is also a file. Retain it byte for
        // byte, even when the new item now has native HFSX attributes.
        if converting, let copy, let dest {
          _ = try copy.item(dest)
          let hidden = try source.item(original).st_flags & UInt32(UF_HIDDEN) != 0
          return try MacMetadata.convertedSidecar(dest, hidden: hidden)
        }
        return Data(SHA256.hash(data: Data()))
      }
      guard native, let copy, let dest else { return try MacMetadata.signature(original) }
      _ = try copy.item(dest)
      let hidden = try converting && source.item(original).st_flags & UInt32(UF_HIDDEN) != 0
      return try MacMetadata.verifiedSignature(from: original, to: dest, markingHidden: hidden)
    }
    if native {
      try permissions(url, source.item(url))
      hash.update(data: try attributes(url, at: copy?.root))
    }
    var queue = [(url, native ? copy?.root : nil)]
    while let (folder, other) = queue.popLast() {
      for name in try source.contents(folder) {
        try Task.checkCancellation()
        let file = folder.appendingPathComponent(name)
        let s = try source.item(file)
        let directory = s.st_mode & S_IFMT == S_IFDIR
        let path = file.path.utf8.dropFirst(url.path.utf8.count)
        // macOS denies xattr operations on AppleDouble files themselves.
        // The sidecar is hashed as raw bytes, and the logical xattrs are
        // verified independently on the item they describe.
        let destination = other?.appendingPathComponent(name)
        let proof = try attributes(file, at: destination)
        integer(Int64(path.count))
        hash.update(data: Data(path))
        integer(directory ? -1 : s.st_size)
        for t in [s.st_birthtimespec, s.st_mtimespec] {
          integer(Int64(t.tv_sec))
          integer(converting ? 0 : Int64(t.tv_nsec))
        }
        if native {
          try permissions(file, s)
        } else {
          integer(Int64(s.st_flags & UInt32(UF_HIDDEN)))
        }
        hash.update(data: proof)
        if directory {
          queue.append((file, destination))
        } else {
          hash.update(data: try fileDigest(file))
        }
      }
    }
    try Mount.checkOwner(owner, at: url)
    return Data(hash.finalize())
  }

  /// Walk only the scratch destination. Never descend through a symbolic link
  /// or a foreign device, even to remove a file that disappeared on the source.
  private func discard(_ path: URL) throws {
    var queue = [(path, false)]
    while let (file, visited) = queue.popLast() {
      try Task.checkCancellation()
      let s = try item(file)
      if s.st_mode & S_IFMT == S_IFREG {
        guard unlink(file.path) == 0 else { throw Self.changed }
      } else if visited {
        guard rmdir(file.path) == 0 else { throw Self.changed }
      } else {
        queue.append((file, true))
        for name in try contents(file) {
          queue.append((file.appendingPathComponent(name), false))
        }
      }
    }
  }

  private func copyBytes(from file: URL, to dest: URL, on other: Self, size: Int64) throws {
    let input = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard input >= 0 else { throw Self.changed }
    defer { close(input) }
    var s = stat()
    guard fstat(input, &s) == 0, s.st_dev == device, s.st_size == size,
      s.st_mode & S_IFMT == S_IFREG,
      try other.item(dest.deletingLastPathComponent()).st_mode & S_IFMT == S_IFDIR
    else { throw Self.changed }
    let output = Darwin.open(dest.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard output >= 0 else { throw Self.changed }
    let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
    defer { try? handle.close() }
    guard fstat(output, &s) == 0, s.st_dev == other.device else { throw Self.changed }
    let source = FileHandle(fileDescriptor: input, closeOnDealloc: false)
    var remaining = size
    while remaining > 0 {
      try Task.checkCancellation()
      guard let data = try source.readChunk(upToCount: Int(min(remaining, 1 << 20))), !data.isEmpty
      else { throw Self.changed }
      try handle.write(contentsOf: data)
      remaining -= Int64(data.count)
    }
    try handle.close()
  }

  // Both views are private. Copy only the native metadata of the
  // currently inspected pair, keeping the existing data extents intact.
  private func restore(from file: URL, on source: Self, at dest: URL) throws {
    let s = try source.item(file)
    var d = try item(dest)
    if hfs {
      guard s.st_mode & S_IFMT == d.st_mode & S_IFMT else { throw Self.changed }
      let converting = !source.hfs
      let mode = converting ? Self.convertedMode(s) : s.st_mode & 0o1777
      let sidecar = converting && file != source.root && file.lastPathComponent.hasPrefix("._")
      var flags: copyfile_flags_t = 0
      if !sidecar, try !MacMetadata.inspect(file).isEmpty || !MacMetadata.inspect(dest).isEmpty {
        flags |= copyfile_flags_t(COPYFILE_XATTR)
      }
      if try Self.accessList(of: file) != Self.accessList(of: dest) {
        flags |= copyfile_flags_t(COPYFILE_ACL)
      }
      if flags != 0 || mode != d.st_mode & 0o7777 {
        let input = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw Self.changed }
        defer { close(input) }
        let output = Darwin.open(dest.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard output >= 0 else { throw Self.changed }
        defer { close(output) }
        var pinned = stat()
        guard fstat(input, &pinned) == 0, pinned.st_dev == source.device, pinned.st_ino == s.st_ino,
          fstat(output, &pinned) == 0, pinned.st_dev == device, pinned.st_ino == d.st_ino,
          flags == 0 || fcopyfile(input, output, nil, flags) == 0,
          mode == d.st_mode & 0o7777 || fchmod(output, mode) == 0
        else { throw Self.changed }
        d = try item(dest)
      }
    }
    let hidden = UInt32(UF_HIDDEN)
    if s.st_flags & hidden != d.st_flags & hidden {
      guard chflags(dest.path, (d.st_flags & ~hidden) | (s.st_flags & hidden)) == 0
      else { throw Self.changed }
    }
    if dest == root && !source.hfs { return }  // HFSX regenerates the root dates at attach.
    if d.st_birthtimespec.tv_sec == s.st_birthtimespec.tv_sec,
      d.st_birthtimespec.tv_nsec == s.st_birthtimespec.tv_nsec,
      d.st_mtimespec.tv_sec == s.st_mtimespec.tv_sec,
      d.st_mtimespec.tv_nsec == s.st_mtimespec.tv_nsec
    {
      return
    }
    var attr = attrlist()
    attr.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attr.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
    var dates = [s.st_birthtimespec, s.st_mtimespec]
    if hfs && !source.hfs {
      for i in dates.indices { dates[i].tv_nsec = 0 }
    }
    let ok = dates.withUnsafeMutableBytes { bytes in
      setattrlist(dest.path, &attr, bytes.baseAddress, bytes.count, UInt32(FSOPT_NOFOLLOW))
    }
    guard ok == 0 else { throw Self.changed }
  }

  static func mirror(
    _ from: URL, owner: Bridge, to root: URL, targetOwner: Bridge,
    upgrade: EditSession.ConversionReview? = nil
  ) throws -> Data {
    let source = try Self(from, owner: owner)
    let target = try Self(root, owner: targetOwner)
    var review = upgrade
    guard let destination = targetOwner.edits, source.device != target.device,
      review != nil
        ? !source.hfs && target.hfs && targetOwner.image?.exFATDates == true
        : source.hfs == target.hfs
    else { throw changed }
    var work = [(from, root, false)]
    while let (folder, dest, finish) = work.popLast() {
      try Task.checkCancellation()
      if finish {
        try target.restore(from: folder, on: source, at: dest)
        continue
      }
      let names = try source.contents(folder)
      let visible = Set(names.map { Data($0.utf8) })
      let present = try target.contents(dest)
      var existing = Set<Data>()
      for name in present {
        let bytes = Data(name.utf8)
        let dst = dest.appendingPathComponent(name)
        if !visible.contains(bytes) {
          try target.discard(dst)
          continue
        }
        let src = folder.appendingPathComponent(name)
        let left = try source.item(src)
        let right = try target.item(dst)
        if left.st_mode & S_IFMT != right.st_mode & S_IFMT {
          try target.discard(dst)
        } else {
          existing.insert(bytes)
        }
      }
      if folder != from || target.hfs { work.append((folder, dest, true)) }
      for name in names {
        try Task.checkCancellation()
        let src = folder.appendingPathComponent(name)
        let dst = dest.appendingPathComponent(name)
        let s = try source.item(src)
        let exists = existing.contains(Data(name.utf8))
        if s.st_mode & S_IFMT == S_IFDIR {
          if !exists {
            _ = try target.item(dest)
            guard mkdir(dst.path, 0o700) == 0 else { throw changed }
          }
          work.append((src, dst, false))
          continue
        }
        // Preserve unchanged extents from the new base, including very large
        // originals. Equality of size/date alone cannot prove unchanged bytes.
        var equal = false
        var digest: Data?
        if exists {
          if try target.item(dst).st_size == s.st_size {
            digest = try fileDigest(src)
            equal = try digest == fileDigest(dst)
          }
          if !equal { try target.discard(dst) }
        }
        try review?.observe(
          src, at: from, item: s, digest: digest, matchesBase: equal,
          hasSidecar: visible.contains(Data(("._" + name).utf8)))
        if !equal { try source.copyBytes(from: src, to: dst, on: target, size: s.st_size) }
        try target.restore(from: src, on: source, at: dst)
      }
    }
    let expected = try digest(from, owner: owner, copy: target)
    try Mount.checkOwner(targetOwner, at: root)
    if let review { try destination.drafts.registerForReview(review.paths) }
    return expected
  }
}
