import Foundation

extension ConnectionRecord {
  /// Keep the verified file open from publication through the restore.
  /// A new file at the same path (even with the same bytes) isn't this copy.
  package struct ExportedOriginal: Sendable {
    private let target: ExportFile
    private let file: FileHandle
    private let stamp: CopyStamp
    private static var changed: Failure {
      Failure(L("A cópia da lista mudou. Salve o original novamente antes de restaurar."), 412)
    }

    private static func privateFile(_ descriptor: Int32) throws -> CopyStamp {
      var info = stat()
      var fs = statfs()
      guard fstat(descriptor, &info) == 0, info.st_mode & 0o077 == 0,
        fstatfs(descriptor, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0
      else {
        throw Failure(L("Escolha uma pasta local que permita salvar a lista com acesso privado."))
      }
      return try CopyStamp(info)
    }

    /// A damaged preference has no trusted length. Never read an unbounded
    /// replacement or disturb the shared offset of the published file.
    private static func compare(_ original: Data, descriptor: Int32) throws {
      guard try privateFile(descriptor).modified.bytes == original.count else { throw changed }
      try original.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return }
        var buffer = [UInt8](repeating: 0, count: min(65536, bytes.count))
        try buffer.withUnsafeMutableBytes { data in
          var offset = 0
          while offset < bytes.count {
            try Task.checkCancellation()
            let size = min(data.count, bytes.count - offset)
            let count = pread(descriptor, data.baseAddress, size, off_t(offset))
            if count < 0 && errno == EINTR { continue }
            guard count > 0, memcmp(data.baseAddress, base.advanced(by: offset), count) == 0
            else { throw changed }
            offset += count
          }
        }
      }
    }

    @concurrent package static func save(
      _ original: Data, to url: URL, in folder: LocalCopyFolder
    ) async throws -> Self {
      try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
        let target = try ExportFile(url, in: folder)
        var retained: FileHandle?
        try target.publish(requiredBytes: Int64(original.count)) { file, _ in
          // Check the effective owner and permissions before exposing any
          // menu fields, including on volumes which ignore the creation mode.
          _ = try privateFile(file.fileDescriptor)
          try file.write(contentsOf: original)
        } verify: { file in
          try compare(original, descriptor: file.fileDescriptor)
          let fd = fcntl(file.fileDescriptor, F_DUPFD_CLOEXEC, 0)
          guard fd >= 0 else { throw ExportFile.ioError() }
          retained = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        guard let retained else { throw changed }
        let saved = Self(
          target: target, file: retained, stamp: try privateFile(retained.fileDescriptor))
        try compare(original, descriptor: retained.fileDescriptor)
        try saved.validate()
        return saved
      }
    }

    @concurrent package func verify(_ original: Data) async throws {
      try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
        try validate()
        try Self.compare(original, descriptor: file.fileDescriptor)
        try validate()
      }
    }

    /// The short final identity check runs immediately before committing
    /// the index, after all async review and content reads have completed.
    package func validate() throws {
      try Task.checkCancellation()
      try target.parent.requireParent(of: target.url)
      guard try Self.privateFile(file.fileDescriptor) == stamp,
        try CopyStamp(at: target.name, in: target.parent.handle.fileDescriptor) == stamp
      else { throw Self.changed }
    }
  }
}
