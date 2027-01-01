import Foundation

/// One new, verified file at a specific open directory. Do not reopen any
/// destination by absolute path, even when cleaning up an interrupted copy.
package struct ExportFile: Sendable {
  let url: URL
  let parent: SelectedDirectory
  var name: String { url.lastPathComponent }
  private let isExFAT: Bool

  #if DEBUG
    enum Point { case creating, writing, publishing, published }
    @TaskLocal static var intercept: (@Sendable (Point, URL) throws -> Void)?
    @TaskLocal static var disableClone = false
    @TaskLocal static var copied: (@Sendable (Int64) -> Void)?
  #endif

  init(_ url: URL, in folder: LocalCopyFolder? = nil) throws {
    try Task.checkCancellation()
    guard url.isFileURL, validComponent(url.lastPathComponent) else {
      throw SelectedDirectory.changed
    }
    self.url = url
    parent = try folder?.directory ?? SelectedDirectory(url.deletingLastPathComponent())
    var fs = statfs()
    guard fstatfs(parent.handle.fileDescriptor, &fs) == 0 else { throw SelectedDirectory.changed }
    isExFAT = withUnsafeBytes(of: fs.f_fstypename) {
      String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self).lowercased() == "exfat"
    }
    try parent.requireParent(of: url)
    try parent.requireFree(name)
    if isExFAT { try checkSidecar() }
  }

  /// Settings exports also support folders on network volumes.
  @concurrent package static func inspect(_ url: URL) async throws -> ExportFile {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try Self(url)
    }
  }

  static func ioError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }

  /// Only clone for full copies. The original-byte export intentionally
  /// excludes private attributes used by the local disk archive.
  private func create(_ temp: String, cloning source: Int32?) throws -> (FileHandle, Bool) {
    let dir = parent.handle.fileDescriptor
    var clone = source != nil
    #if DEBUG
      if Self.disableClone { clone = false }
    #endif
    if clone, let source, fclonefileat(source, dir, temp, UInt32(CLONE_ACL)) != 0 {
      guard [EXDEV, ENOTSUP, EINVAL, EPERM, EACCES].contains(errno) else { throw Self.ioError() }
      clone = false
    }
    let flags = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    let fd =
      clone
      ? openat(dir, temp, O_RDONLY | flags)
      : openat(dir, temp, O_CREAT | O_EXCL | O_RDWR | flags, 0o600)
    guard fd >= 0 else { throw Self.ioError() }
    return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), clone)
  }

  func publish(
    cloning source: Int32? = nil, requiredBytes: Int64 = 0,
    write: (FileHandle, Bool) throws -> Void,
    verify: (FileHandle) throws -> Void
  ) throws {
    try Task.checkCancellation()
    if isExFAT {
      try publishReserved(requiredBytes: requiredBytes, write: write, verify: verify)
      return
    }
    let dir = parent.handle.fileDescriptor
    defer { withExtendedLifetime(parent) {} }
    let temp = ".Mountly-" + UUID().uuidString + ".partial"
    #if DEBUG
      let path = url.deletingLastPathComponent().appending(path: temp)
      try Self.intercept?(.creating, path)
    #endif
    try parent.requireParent(of: url)
    let (file, cloned) = try create(temp, cloning: source)
    let fd = file.fileDescriptor
    var installed = false
    defer {
      if !installed, let owned = try? CopyStamp(fd) { try? owned.remove(temp, in: dir) }
      try? file.close()
    }
    guard try CopyStamp(fd) == CopyStamp(at: temp, in: dir) else { throw CopyNode.changed }
    #if DEBUG
      try Self.intercept?(.writing, path)
    #endif
    try parent.requireParent(of: url)
    guard try CopyStamp(fd) == CopyStamp(at: temp, in: dir) else { throw CopyNode.changed }
    try Task.checkCancellation()
    try write(file, cloned)
    try RecoverySync.commit(fd)
    let written = try CopyStamp(fd)
    try file.seek(toOffset: 0)
    try verify(file)
    #if DEBUG
      try Self.intercept?(.publishing, path)
    #endif
    try Task.checkCancellation()
    try parent.requireParent(of: url)
    guard try CopyStamp(fd) == written, try CopyStamp(at: temp, in: dir) == written else {
      throw CopyNode.changed
    }
    guard renameatx_np(dir, temp, dir, name, UInt32(RENAME_EXCL)) == 0 else {
      throw Failure(L("Não foi possível publicar a cópia sem substituir o destino."))
    }
    installed = true
    #if DEBUG
      try Self.intercept?(.published, url)
    #endif
    // Once visible, never undo a publication, even on a failed sync.
    try RecoverySync.commit(dir)
    try parent.requireParent(of: url)
    let visible = try CopyStamp(at: name, in: dir)
    guard try CopyStamp(fd) == visible, visible.modified == written.modified else {
      throw CopyNode.changed
    }
  }

  func copy(
    from source: URL?, verifiedIdentity: ((CopyStamp) -> Void)? = nil,
    digest: Data, metadata: Bool = false,
    inspected: EditSession.InspectedFile? = nil,
    restoring tags: RecoveredFinderTags? = nil,
    recheck: () throws -> Void = {}
  ) throws {
    guard tags == nil || (!metadata && !isExFAT) else { throw FinderDocumentReceipt.invalid }
    var input: Int32?
    var requiredBytes: Int64 = 0
    defer { if let input { close(input) } }
    if let source {
      let fd = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw Self.ioError() }
      input = fd
      try inspected?.recheck(descriptor: fd)
      var state = stat()
      guard fstat(fd, &state) == 0, state.st_mode & S_IFMT == S_IFREG else {
        throw CopyNode.changed
      }
      requiredBytes =
        isExFAT && metadata
        ? try MacMetadata.archiveBytes(source, payload: state.st_size) : state.st_size
    }
    try publish(cloning: metadata ? input : nil, requiredBytes: requiredBytes) { file, cloned in
      if let input, !cloned {
        let flags = copyfile_flags_t(
          metadata ? (isExFAT ? COPYFILE_DATA | COPYFILE_XATTR : COPYFILE_ALL) : COPYFILE_DATA)
        try Self.stream(input, to: file.fileDescriptor, flags: flags)
        if isExFAT && metadata { try Self.copyDates(from: input, to: file.fileDescriptor) }
      }
      try tags?.install(file.fileDescriptor)
    } verify: { file in
      guard try fileDigest(descriptor: file.fileDescriptor, accepting: { _ in true }) == digest
      else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
      if metadata, let input {
        try MacMetadata.verifyCopy(
          from: input, to: file.fileDescriptor, expected: inspected?.attributes)
        try inspected?.recheck(descriptor: input)
      }
      try tags?.verify(file.fileDescriptor)
      try recheck()
      // A containing package must recognize the inode that we verified
      // on the open handle even after the file has acquired its final name.
      if let verifiedIdentity { verifiedIdentity(try CopyStamp(file.fileDescriptor)) }
    }
  }

  /// The system copies resource forks and tags as well as the main stream.
  /// Stop between blocks, without waiting for sync and a full second read.
  private static func stream(_ input: Int32, to output: Int32, flags: copyfile_flags_t) throws {
    try Task.checkCancellation()
    guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
    defer { copyfile_state_free(state) }
    let callback: copyfile_callback_t = { kind, stage, state, _, _, _ in
      // CONTINUE on an I/O error asks copyfile to retry the failed write.
      if stage == COPYFILE_ERR { return COPYFILE_QUIT }
      #if DEBUG
        if kind == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let copied = Self.copied {
          var bytes: off_t = 0
          if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &bytes) == 0 {
            copied(bytes)
          }
        }
      #endif
      return Task.isCancelled ? COPYFILE_QUIT : COPYFILE_CONTINUE
    }
    // STATUS_CB takes the function pointer itself, not its address.
    guard
      copyfile_state_set(
        state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)
      ) == 0
    else { throw ioError() }
    guard fcopyfile(input, output, state, flags) == 0 else {
      let error = ioError()
      try Task.checkCancellation()
      throw error
    }
    try Task.checkCancellation()
  }
}
