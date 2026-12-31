import CryptoKit
import Foundation

extension EditSession {
  package struct InspectedFile: Sendable {
    #if DEBUG
      @TaskLocal static var inspecting: (@Sendable (URL, Bool) throws -> Void)?
    #endif
    package let bytes: Int64
    package let text: String?
    package let checksum: String
    let digest: Data
    let attributes: Data?
    private let identity: Identity
    struct Identity: Equatable, Sendable {
      let stamp: Stamp
      let device: dev_t
      let inode: ino_t
      let seconds: Int
      let nanos: Int
      init(_ url: URL) throws {
        var s = stat()
        guard url.isFileURL, lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else {
          throw Failure(L("Selecione um arquivo."))
        }
        self.init(s)
      }

      init(_ s: stat) {
        device = s.st_dev
        inode = s.st_ino
        stamp = Stamp(s)
        seconds = s.st_ctimespec.tv_sec
        nanos = s.st_ctimespec.tv_nsec
      }
    }

    init(
      _ url: URL, metadata: Bool = false, retained: RetainedCopy? = nil
    ) throws {
      try Task.checkCancellation()
      let before = try Identity(url)
      let file: FileHandle
      if let retained {
        guard url == retained.url else { throw Failure(L("Selecione um arquivo.")) }
        try retained.validate()
        file = retained.file
      } else {
        let opened = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard opened >= 0 else { throw Failure(L("Leitura incompleta.")) }
        file = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
      }
      defer { withExtendedLifetime(file) {} }
      let fd = file.fileDescriptor
      func check() throws {
        var state = stat()
        guard fstat(fd, &state) == 0, state.st_mode & S_IFMT == S_IFREG,
          state.st_size >= 0, Identity(state) == before
        else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
      }
      try check()
      bytes = before.stamp.bytes
      identity = before
      #if DEBUG
        try Self.inspecting?(url, true)
      #endif
      if bytes <= 32 << 10 {
        // Bound the preview even if the file grows or is exchanged during the read.
        var data = Data(count: Int(bytes) + 1)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard n == bytes else { throw Failure(L("Leitura incompleta.")) }
        data.removeLast()
        digest = Data(SHA256.hash(data: data))
        text = data.contains(0) ? nil : String(data: data, encoding: .utf8)
      } else {
        digest = try fileDigest(descriptor: fd) { Identity($0) == before }
        text = nil
      }
      attributes = metadata ? try MacMetadata.signature(descriptor: fd) : nil
      checksum = lowerHex(digest)
      #if DEBUG
        try Self.inspecting?(url, false)
      #endif
      try Task.checkCancellation()
      try check()
      try recheck(url)
      try retained?.validate()
    }
    func recheck(_ url: URL) throws {
      guard try identity == Identity(url) else {
        throw Failure(L("Arquivo modificado durante a cópia."))
      }
    }
    func recheck(descriptor: Int32) throws {
      var state = stat()
      guard fstat(descriptor, &state) == 0, state.st_mode & S_IFMT == S_IFREG,
        Identity(state) == identity
      else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
    }
    func independent(of other: Self) -> Bool {
      identity.device != other.identity.device || identity.inode != other.identity.inode
    }
  }

  package struct RecoveryComparison: Sendable {
    package let backup: InspectedFile
    package let other: InspectedFile
    package let sameAttributes: Bool
    package var identical: Bool { backup.digest == other.digest }
  }

  /// Bind the independent file before the confirmation dialog. Even a
  /// byte-identical replacement is not the file selected by the user.
  package struct RetainedCopy: Sendable {
    package let url: URL
    private let folder: LocalCopyFolder
    fileprivate let file: FileHandle
    private let identity: InspectedFile.Identity

    @concurrent package static func select(_ url: URL, in folder: LocalCopyFolder) async throws
      -> Self
    {
      try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
        try openOnFileQueue(url, in: folder)
      }
    }

    static func openOnFileQueue(_ url: URL, in folder: LocalCopyFolder) throws -> Self {
      try Task.checkCancellation()
      try folder.requireParent(of: url)
      let fd = openat(
        folder.handle.fileDescriptor, url.lastPathComponent,
        O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw Failure(L("Selecione um arquivo.")) }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var state = stat()
      guard fstat(fd, &state) == 0, state.st_mode & S_IFMT == S_IFREG else {
        throw Failure(L("Selecione um arquivo."))
      }
      let result = Self(url: url, folder: folder, file: file, identity: .init(state))
      try result.validate()
      return result
    }

    var volumePath: String { folder.volumePath }

    var bytes: Int64 { identity.stamp.bytes }

    /// A helper which reads sequentially must not consume the selection's
    /// file position. A dup or a /dev/fd open can share that position.
    func independentReader() throws -> FileHandle {
      try validate()
      let fd = openat(
        folder.handle.fileDescriptor, url.lastPathComponent,
        O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw Failure(L("Leitura incompleta.")) }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        InspectedFile.Identity(info) == identity
      else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
      try validate()
      return handle
    }

    func validate() throws {
      try Task.checkCancellation()
      try folder.requireParent(of: url)
      var state = stat()
      guard fstat(file.fileDescriptor, &state) == 0, identity == InspectedFile.Identity(state),
        fstatat(folder.handle.fileDescriptor, url.lastPathComponent, &state, AT_SYMLINK_NOFOLLOW)
          == 0,
        state.st_mode & S_IFMT == S_IFREG, identity == InspectedFile.Identity(state)
      else { throw Failure(L("Arquivo modificado durante a cópia."), 412) }
    }
  }
}
