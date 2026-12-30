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
