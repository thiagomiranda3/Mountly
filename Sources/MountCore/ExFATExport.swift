import Foundation

extension ExportFile {
  // exFAT on macOS rejects both RENAME_EXCL and hard links. A prior
  // existence check followed by rename would overwrite a competing writer.
  // Reserve the final name exclusively instead. Keep incomplete bytes hidden
  // in Finder until both the payload and any metadata have been checked.
  func publishReserved(
    requiredBytes: Int64, write: (FileHandle, Bool) throws -> Void,
    verify: (FileHandle) throws -> Void
  ) throws {
    let dir = parent.handle.fileDescriptor
    defer { withExtendedLifetime(parent) {} }
    #if DEBUG
      try Self.intercept?(.creating, url)
    #endif
    try parent.requireParent(of: url)
    try checkSidecar()
    // Avoid reserving a hidden name for content that cannot fit. A
    // competing write can still consume space, so keep every I/O check.
    var fs = statfs()
    guard fstatfs(dir, &fs) == 0, fs.f_bsize > 0, requiredBytes >= 0,
      UInt64(fs.f_bavail) > UInt64(requiredBytes) / UInt64(fs.f_bsize)
    else { throw StagingSpace.full }
    try Task.checkCancellation()
    let fd = openat(
      dir, name,
      O_CREAT | O_EXCL | O_EXLOCK | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      if errno == EEXIST { throw Failure(L("Escolha um nome novo para a cópia.")) }
      throw Self.ioError()
    }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    let hidden = UInt32(UF_HIDDEN)
    func checkedFlags(_ expected: Bool) throws -> UInt32 {
      try parent.requireParent(of: url)
      var s = stat()
      guard fstat(fd, &s) == 0, (s.st_flags & hidden != 0) == expected,
        try CopyStamp(s) == CopyStamp(at: name, in: dir)
      else { throw CopyNode.changed }
      return s.st_flags
    }
    do {
      var info = stat()
      guard fstat(fd, &info) == 0, fchflags(fd, info.st_flags | hidden) == 0 else {
        throw Self.ioError()
      }
      try RecoverySync.commit(fd)
      try RecoverySync.commit(dir)
      #if DEBUG
        try Self.intercept?(.writing, url)
      #endif
      try Task.checkCancellation()
      _ = try checkedFlags(true)
      try checkSidecar()
      try write(file, false)
      try RecoverySync.commit(fd)
      let written = try CopyStamp(fd)
      try file.seek(toOffset: 0)
      try verify(file)
      #if DEBUG
        try Self.intercept?(.publishing, url)
      #endif
      try Task.checkCancellation()
      let flags = try checkedFlags(true)
      guard try CopyStamp(fd) == written else { throw CopyNode.changed }
      guard fchflags(fd, flags & ~hidden) == 0 else { throw Self.ioError() }
      #if DEBUG
        try Self.intercept?(.published, url)
      #endif
      try RecoverySync.commit(fd)
      try RecoverySync.commit(dir)
      _ = try checkedFlags(false)
      guard try CopyStamp(fd).modified == written.modified else { throw CopyNode.changed }
    } catch {
      // No atomic way to unlink a name only if it still denotes our open
      // file. Leave the reservation for inspection rather than risk a loss.
      throw Failure(
        L(
          "Cópia exFAT não confirmada. Preserve o original. Confira o nome escolhido no Finder, inclusive entre os arquivos ocultos (⇧⌘.)."
        )
          + "\n" + name + "\n" + error.localizedDescription, 412)
    }
  }

  func checkSidecar() throws {
    // The system maps extended attributes to this sibling on exFAT.
    // Never adopt an orphaned AppleDouble file from another document.
    guard !name.hasPrefix("._") else { throw Failure(L("Escolha um nome novo para a cópia.")) }
    try parent.requireFree("._" + name)
  }

  static func copyDates(from source: Int32, to destination: Int32) throws {
    var info = stat()
    guard fstat(source, &info) == 0 else { throw ioError() }
    var fields = attrlist()
    fields.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    fields.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
    var dates = [info.st_birthtimespec, info.st_mtimespec]
    let result = dates.withUnsafeMutableBytes {
      fsetattrlist(destination, &fields, $0.baseAddress, $0.count, 0)
    }
    guard result == 0 else { throw ioError() }
  }
}
