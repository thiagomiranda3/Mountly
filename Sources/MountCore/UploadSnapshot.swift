import Foundation

/// Freeze the upload before preflight, and hash the same open file the
/// transport will read. No subsequent part ever reopens the staging path.
final class UploadSnapshot: Sendable {
  private let file: FileHandle
  let size: Int64
  let digest: Data
  let cloned: Bool
  var descriptor: Int32 { file.fileDescriptor }

  static var changed: Failure {
    Failure(L("O conteúdo da pendência mudou. Use a exportação local para revisar."), 412)
  }

  init(
    _ source: URL, directory: URL = .temporaryDirectory, allowClone: Bool = true,
    progress: UploadReporter? = nil, reviewed: Entry? = nil
  ) throws {
    try Task.checkCancellation()
    guard source.isFileURL, directory.isFileURL else { throw Self.changed }
    // The preview pinned a real path. Reject a changed ancestor even if a
    // symlink happens to point back to the very same inode and bytes.
    let changed = reviewed == nil ? Self.changed : FolderComparison.changed
    let flagsForLinks = reviewed == nil ? O_NOFOLLOW : O_NOFOLLOW_ANY
    let input = Darwin.open(source.path, O_RDONLY | flagsForLinks | O_NONBLOCK | O_CLOEXEC)
    guard input >= 0 else { throw changed }
    defer { close(input) }
    var before = stat()
    guard fstat(input, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0
    else { throw changed }
    if let reviewed {
      guard ComparisonFolder.localEntry(source.lastPathComponent, before).matchesExactly(reviewed)
      else { throw changed }
    }
    size = before.st_size

    let dir = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { throw StagingSpace.full }
    defer { close(dir) }
    var info = stat()
    var volume = statfs()
    guard fstat(dir, &info) == 0, info.st_uid == geteuid(), fstatfs(dir, &volume) == 0,
      volume.f_flags & UInt32(MNT_LOCAL) != 0
    else { throw StagingSpace.full }

    let name = ".Mountly-" + UUID().uuidString + ".upload"
    let flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    let fd: Int32
    progress?.startingSnapshot(size: size)
    if allowClone, before.st_dev == info.st_dev, before.st_uid == geteuid(),
      before.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
      fclonefileat(input, dir, name, UInt32(CLONE_NOOWNERCOPY)) == 0
    {
      cloned = true
      fd = openat(dir, name, O_RDONLY | flags)
      if fd < 0 { _ = unlinkat(dir, name, 0) }
    } else {
      cloned = false
      fd = openat(dir, name, O_CREAT | O_EXCL | O_RDWR | flags, 0o600)
    }
    guard fd >= 0 else { throw StagingSpace.full }
    file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard unlinkat(dir, name, 0) == 0 else { throw StagingSpace.full }
    if !cloned {
      let count = before.st_size
      try StagingSpace.copy(fd, bytes: count) {
        try Self.copy(input, to: fd, count: count, progress: progress?.step(.copyingSnapshot))
      }
    }
    digest = try fileDigest(descriptor: fd, feedback: progress?.step(.checkingSnapshot)) { frozen in
      frozen.st_size == before.st_size && frozen.st_nlink == 0
    }
    var after = stat()
    if reviewed != nil {
      let current = Darwin.open(source.path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
      guard current >= 0 else { throw changed }
      defer { close(current) }
      guard fstat(current, &after) == 0 else { throw changed }
    } else {
      guard lstat(source.path, &after) == 0 else { throw changed }
    }
    guard after.st_ino == before.st_ino,
      after.st_dev == before.st_dev, EditSession.Stamp(after) == EditSession.Stamp(before),
      after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
      after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
    else { throw changed }
  }

  private static func copy(
    _ input: Int32, to output: Int32, count: Int64, progress: UploadReporter.Step?
  ) throws {
    var remaining = count
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 << 10, alignment: 64)
    defer { buffer.deallocate() }
    while remaining > 0 {
      try Task.checkCancellation()
      let bytes = Darwin.read(input, buffer.baseAddress, min(Int(remaining), buffer.count))
      if bytes < 0 && errno == EINTR { continue }
      guard bytes > 0 else { throw changed }
      var offset = 0
      while offset < bytes {
        let written = Darwin.write(output, buffer.baseAddress?.advanced(by: offset), bytes - offset)
        if written < 0 && errno == EINTR { continue }
        guard written > 0 else { throw StagingSpace.full }
        offset += written
      }
      remaining -= Int64(bytes)
      progress?.update(count - remaining, of: count)
    }
    guard lseek(output, 0, SEEK_SET) == 0 else { throw changed }
  }
}
