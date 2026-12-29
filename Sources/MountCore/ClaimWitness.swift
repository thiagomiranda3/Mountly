import CMount
import CryptoKit
import Foundation
import Synchronization

extension Profile {
  // Opaque per-profile code. No hostname, login or hardware identity on the server.
  package var writerCode: String {
    SHA256.hash(data: Data(id.uuidString.utf8)).prefix(6)
      .map { String(format: "%02X", $0) }.joined()
  }

  static func writerCode(in name: String, prefix: String) -> String? {
    guard name.hasPrefix(prefix), name.hasSuffix(".lock") else { return nil }
    let tail = name.dropFirst(prefix.count).dropLast(5)
    let code = tail.prefix(12)
    guard tail.count == 49, tail.dropFirst(12).first == "-", code.allSatisfy({ $0.isHexDigit }),
      UUID(uuidString: String(tail.dropFirst(13))) != nil else { return nil }
    return String(code)
  }
}

/// The witness is never sent to the server. Recovery requires the original
/// local inode, an intact journal, a matching destination and an unlocked file.
struct ClaimWitness: Sendable {
  struct Identity: Codable, Sendable, Equatable {
    let device: dev_t
    let inode: ino_t
    let seconds: Int
    let nanos: Int
    let volume: String

    init(_ info: stat, volume: String) {
      device = info.st_dev
      inode = info.st_ino
      seconds = info.st_birthtimespec.tv_sec
      nanos = info.st_birthtimespec.tv_nsec
      self.volume = volume
    }
  }
  static var uncertain: Failure {
    Failure(L("Reserva ausente, ocupada ou de origem incerta. Preserve os arquivos e confira o servidor."), 412)
  }
  let identity: Identity
  // All copies of a writer own one lease. A review can end early, while
  // the writer releases only on destruction of the last logical owner.
  private final class Lease: Sendable {
    let descriptor: Mutex<Int32>
    init(_ fd: Int32) { descriptor = Mutex(fd) }
    func finish() {
      descriptor.withLock { fd in
        guard fd >= 0 else { return }
        claim_unlock_and_close(fd)
        fd = -1
      }
    }
    deinit { finish() }
  }
  private let handle: Lease
  private let reviewing: Bool
  private static func file(_ folder: URL) -> URL { folder.appendingPathComponent("writer.lock") }
  init(folder: URL, create: Bool) throws {
    let url = Self.file(folder)
    var dir = stat()
    guard lstat(folder.path, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR,
      dir.st_uid == geteuid() else { throw Self.uncertain }
    let volume = try folder.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey])
    guard volume.volumeIsLocal == true, let uuid = volume.volumeUUIDString, !uuid.isEmpty else {
      throw Self.uncertain
    }
    let options = O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK
    let fd = Darwin.open(url.path, create ? options | O_CREAT | O_EXCL : options, 0o600)
    guard fd >= 0 else {
      if !create && errno == EWOULDBLOCK {
        throw Failure(L("O arquivo de reserva ainda está em uso. Tente novamente após concluir a gravação."), 412)
      }
      throw Self.uncertain
    }
    let file = Lease(fd)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_dev == dir.st_dev, info.st_nlink == 1, info.st_uid == geteuid()
    else { throw Self.uncertain }
    identity = Identity(info, volume: uuid)
    handle = file
    reviewing = !create
    if create { try RecoverySync.commit(fd) }
  }
  // Only the shorter-lived *review* belongs to the caller of checkClaim.
  // Close before it hands control back, even if a worker still holds a copy.
  func finishReview() {
    if reviewing { handle.finish() }
  }

  #if DEBUG
    func duplicateForTest() -> Int32 {
      handle.descriptor.withLock { fd in fcntl(fd, F_DUPFD_CLOEXEC, 0) }
    }
  #endif
  static func stillOwns(_ folder: URL, identity: Identity) -> Bool {
    var info = stat()
    return lstat(Self.file(folder).path, &info) == 0 && info.st_nlink == 1
      && Identity(info, volume: identity.volume) == identity
  }
}

package struct ClaimReview: Sendable, Equatable {
  let item: PendingUpload
  package let marker: String
  package let owner: String
  let directory: Entry
  let original, backup, temporary: Entry?
  let generation: UInt64
  package var hasOriginal: Bool { original != nil }
  package var hasBackup: Bool { backup != nil }
  package var hasTemporary: Bool { temporary != nil }
}
