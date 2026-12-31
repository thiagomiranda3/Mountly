import Foundation
import Testing

@testable import MountCore

#if DEBUG
  /// Sparse over-limit selection, followed by a position-dependent pattern.
  /// Both providers use exactly the same blocks and local size constraints.
  func cloudCopyPattern(_ url: URL, mib: Int, service: CloudCopySource.Service, offset: Int = 0)
    async throws
  {
    try #require((1...1024).contains(mib))
    try Data().write(to: url, options: .withoutOverwriting)
    let writer = try FileHandle(forWritingTo: url)
    try writer.truncate(atOffset: UInt64(CloudCopySource.chunkedLimit) + 1)
    await #expect(throws: Failure.self) { try await CloudCopySource.select(url, for: service) }
    try writer.truncate(atOffset: 0)
    try writer.seek(toOffset: 0)
    for block in offset..<(offset + mib * 16) {
      var bytes = Data(repeating: UInt8(truncatingIfNeeded: block), count: 64 << 10)
      withUnsafeBytes(of: UInt64(block).littleEndian) { bytes.replaceSubrange(0..<8, with: $0) }
      try writer.write(contentsOf: bytes)
    }
    try writer.close()
  }
#endif
