import CryptoKit
import Foundation

/// Only used while checking a managed copy. Each read is bounded by the
/// size approved at open time, independent of a writer appending more data.
struct CopyDigestReader {
  private var buffer = Data()
  private var nextUpdate: ContinuousClock.Instant?

  mutating func releaseBuffer() { buffer = Data() }

  mutating func shouldReport() -> Bool {
    let now = ContinuousClock.now
    if let nextUpdate, nextUpdate > now { return false }
    nextUpdate = now + .milliseconds(200)
    return true
  }

  /// The caller owns the hash and may continue it with downloaded bytes.
  /// No borrowed pointer or file cursor survives this operation.
  mutating func read(
    _ fd: Int32, at offset: Int64, until end: Int64, into hash: inout SHA256
  ) throws -> Int64 {
    guard offset >= 0, offset < end else { throw CopyNode.changed }
    if buffer.isEmpty { buffer = Data(count: Int(min(1 << 20, end - offset))) }
    return try buffer.withUnsafeMutableBytes { bytes in
      let limit = min(bytes.count, Int(end - offset))
      while true {
        let count = pread(fd, bytes.baseAddress, limit, offset)
        if count < 0 && errno == EINTR {
          try Task.checkCancellation()
          continue
        }
        guard count > 0 else { throw CopyNode.changed }
        hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[..<count]))
        return offset + Int64(count)
      }
    }
  }
}

/// A pause invalidates all local file proofs sharing the same sequence.
/// There is no open file or allocated data buffer between checks.
struct CopyVerification: Sendable {
  let control: DownloadControl
  let sequence: UInt64

  func digest(
    at path: String, in parent: Int32 = AT_FDCWD, matching stamp: CopyStamp
  ) throws -> Data {
    guard try control.ready(since: sequence) else { throw DownloadPaused() }
    let fd = openat(parent, path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw CopyNode.changed }
    defer { close(fd) }
    let result = try digest(fd, matching: stamp)
    guard try CopyStamp(at: path, in: parent) == stamp else { throw CopyNode.changed }
    return result
  }

  /// A final digest must cover one uninterrupted pass. If a pause
  /// separates the read from publication, the caller rebuilds the proof.
  func digest(
    _ fd: Int32, matching stamp: CopyStamp
  ) throws -> Data {
    guard try control.ready(since: sequence) else { throw DownloadPaused() }
    guard try CopyStamp(fd) == stamp else { throw CopyNode.changed }
    let size = stamp.modified.bytes
    let previous =
      size > 1 << 20
      ? control.setPhase(.checkingLocal(checked: 0, saved: size)) : nil
    defer { if let previous { control.setPhase(previous) } }
    var reader = CopyDigestReader()
    var hash = SHA256()
    var checked: Int64 = 0
    while checked < size {
      guard try control.ready(since: sequence) else { throw DownloadPaused() }
      checked = try reader.read(fd, at: checked, until: size, into: &hash)
      if previous != nil, checked < size, reader.shouldReport() {
        control.setPhase(.checkingLocal(checked: checked, saved: size))
      }
    }
    guard try CopyStamp(fd) == stamp else { throw CopyNode.changed }
    guard try control.ready(since: sequence) else { throw DownloadPaused() }
    return Data(hash.finalize())
  }
}
