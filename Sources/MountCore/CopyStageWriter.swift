import Foundation
import Synchronization

extension CopyStage {
  /// One open file, shared only with the task performing the current read.
  /// A pause joins that task before a retry can rewind the private file.
  final class Writer: Sendable {
    private let state: Mutex<CopyStage>

    init(exclusive url: URL, in folder: LocalCopyFolder) throws {
      try folder.requireParent(of: url)
      state = Mutex(try CopyStage(exclusive: url, parent: folder.handle))
    }

    func restart() throws {
      try state.withLock { file in
        try file.restorePrefix(0)
        try StagingSpace.check(file.file.fileDescriptor)
      }
    }

    func append(_ bytes: Data) throws {
      try Task.checkCancellation()
      try state.withLock { file in
        let before = file.stamp.modified.bytes
        if before >> 22 != (before + Int64(bytes.count)) >> 22 {
          try StagingSpace.check(file.file.fileDescriptor)
        }
        try file.append(bytes)
      }
    }

    func seal(size: Int64) throws -> CopyStamp {
      try state.withLock { file in
        try file.validate()
        guard file.stamp.modified.bytes == size else { throw CopyNode.changed }
        try RecoverySync.commit(file.file.fileDescriptor)
        try file.validate()
        guard try CopyStamp(file.file.fileDescriptor) == file.stamp else { throw CopyNode.changed }
        return file.stamp
      }
    }

    func discard() { state.withLock { $0.removeIfUnchanged() } }
  }
}
