import CryptoKit
import Foundation

extension FolderCopy {
  struct Snapshot: Sendable {
    let root: CopyNode
    let tree: CopyNode
    let progress: CopyStamp
    let header: Data
    let digest: Data
    let records: Int
    let incomplete: Bool
  }

  enum Choice: Sendable {
    case fresh
    case resume(Snapshot)

    var policy: LocalCopyFolder.WorkspacePolicy {
      switch self {
      case .fresh: .fresh
      case .resume: .existing
      }
    }
  }

  /// Read only the private journal. A record is not an assertion that the
  /// file or source still matches. The live plan and file digests are
  /// required after approval, before any of these records are reused.
  static func inspect(_ destination: URL, in parent: LocalCopyFolder) throws -> Choice? {
    try parent.inspectWorkspace(staging(destination), missing: Choice.fresh) { fd, root in
      let tree = try node(child("", in: fd, device: root.device))
      let stamp = try CopyStamp(at: "progress", in: fd)
      let length = Int(stamp.modified.bytes)
      guard stamp.node.device == root.device,
        (headerSize...(headerSize + 200_000 * recordSize)).contains(length)
      else { return nil }
      let log = openat(fd, "progress", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard log >= 0 else { return nil }
      let file = FileHandle(fileDescriptor: log, closeOnDealloc: true)
      defer { try? file.close() }
      guard try CopyStamp(log) == stamp,
        let header = try file.readChunk(upToCount: headerSize), header.count == headerSize
      else { return nil }
      var hash = SHA256()
      hash.update(data: header)
      var loaded = headerSize
      var index = 0
      while loaded < length {
        try Task.checkCancellation()
        let count = min(recordSize * 1024, length - loaded)
        guard let page = try file.readChunk(upToCount: count), page.count == count else {
          return nil
        }
        hash.update(data: page)
        for n in 0..<(count / recordSize) {
          let start = n * recordSize
          let value = page[start..<(start + recordSize)]
          guard value == receipt(index, value.prefix(32), identity: header) else { return nil }
          index += 1
        }
        loaded += count
      }
      guard try CopyStamp(log) == stamp, try CopyStamp(at: "progress", in: fd) == stamp,
        try node(child("", in: fd, device: root.device)) == tree
      else { return nil }
      return .resume(
        Snapshot(
          root: root, tree: tree, progress: stamp, header: header, digest: Data(hash.finalize()),
          records: index, incomplete: length != headerSize + index * recordSize))
    }
  }
}
