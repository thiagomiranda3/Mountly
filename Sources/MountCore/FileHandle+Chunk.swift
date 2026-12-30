import Foundation

extension FileHandle {
  /// Consecutive reads can happen in a single Swift task or a synchronous
  /// volume callback. Drain Foundation's temporary objects after each read.
  /// Returned bytes retain their own storage until the consumer releases it.
  func readChunk(upToCount limit: Int) throws -> Data? {
    try autoreleasepool { try read(upToCount: limit) }
  }
}
