import CryptoKit
import Darwin

// A successful getxattr is not proof of its bytes. While an AppleDouble
// index changes the offset and value may come from different layouts.
// Check ordinary attributes in the existing bounded buffer. For typical
// small tags and timestamps a short comparison avoids two extra hashes.
enum MacAttributeValue {
  /// Ask for common lists in one syscall. A measurement followed by
  /// listxattr can race a new last-used timestamp or a Finder tag.
  static func names(_ read: (UnsafeMutablePointer<CChar>?, Int) -> Int) -> [String]? {
    func parse(_ bytes: UnsafeBufferPointer<CChar>) -> [String]? {
      if bytes.isEmpty { return [] }
      guard bytes.last == 0 else { return nil }
      var result = [String]()
      var start = 0
      for i in bytes.indices where bytes[i] == 0 {
        let part = UnsafeBufferPointer(rebasing: bytes[start..<i])
        guard start < i,
          let name = String(validating: UnsafeRawBufferPointer(part), as: UTF8.self)
        else { return nil }
        result.append(name)
        start = i + 1
      }
      return result
    }
    return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 1024) { small in
      let n = read(small.baseAddress, small.count)
      if n >= 0 {
        guard n <= small.count else { return nil }
        return parse(UnsafeBufferPointer(rebasing: UnsafeBufferPointer(small)[..<n]))
      }
      guard errno == ERANGE else { return nil }
      let size = read(nil, 0)
      guard size > small.count, size <= 1 << 20 else { return nil }
      var large = [CChar](repeating: 0, count: size)
      return large.withUnsafeMutableBufferPointer { buffer in
        guard read(buffer.baseAddress, size) == size else { return nil }
        return parse(UnsafeBufferPointer(buffer))
      }
    }
  }

  static func confirm(
    _ buffer: UnsafeMutableRawBufferPointer,
    reread: (UnsafeMutableRawBufferPointer) throws -> Int
  ) rethrows -> Bool {
    if buffer.count <= 1024 {
      return try withUnsafeTemporaryAllocation(byteCount: buffer.count, alignment: 16) { original in
        original.copyMemory(from: UnsafeRawBufferPointer(buffer))
        guard try reread(buffer) == buffer.count else { return false }
        return original.elementsEqual(buffer)
      }
    }
    func digest() -> SHA256.Digest {
      var hash = SHA256()
      hash.update(bufferPointer: UnsafeRawBufferPointer(buffer))
      return hash.finalize()
    }
    let original = digest()
    guard try reread(buffer) == buffer.count else { return false }
    return digest() == original
  }
}
