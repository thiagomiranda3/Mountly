import CryptoKit
import Foundation

extension EditSession {
  package struct InspectedFile: Sendable {
    package let bytes: Int64
    package let text: String?
    package let checksum: String
    let digest: Data
    private let identity: Identity
    private struct Identity: Equatable, Sendable {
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
        device = s.st_dev
        inode = s.st_ino
        stamp = Stamp(s)
        seconds = s.st_ctimespec.tv_sec
        nanos = s.st_ctimespec.tv_nsec
      }
    }

    init(_ url: URL) throws {
      let before = try Identity(url)
      bytes = before.stamp.bytes
      identity = before
      if bytes <= 32 << 10 {
        // Bound the preview even if the file grows or is exchanged during the read.
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(L("Leitura incompleta.")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let data = try file.read(upToCount: Int(bytes) + 1) ?? Data()
        guard data.count == bytes else { throw Failure(L("Leitura incompleta.")) }
        digest = Data(SHA256.hash(data: data))
        text = data.contains(0) ? nil : String(data: data, encoding: .utf8)
      } else {
        digest = try fileDigest(url)
        text = nil
      }
      checksum = digest.map { String(format: "%02x", $0) }.joined()
      try recheck(url)
    }
    func recheck(_ url: URL) throws {
      guard try identity == Identity(url) else {
        throw Failure(L("Arquivo modificado durante a cópia."))
      }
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
}
