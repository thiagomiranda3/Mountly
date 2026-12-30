import CryptoKit
import Foundation

/// A saved prefix and a later response must overlap byte for byte. A
/// repeated DAV ETag is insufficient evidence when a server derives it
/// from a coarse timestamp. Never append from the new response until
/// the overlap has been checked, even if it ends inside a callback.
struct DAVPrefix {
  private let expected: SHA256.Digest
  private var hash = SHA256()
  private(set) var remaining: Int64

  init(size: Int64, digest: SHA256.Digest) {
    remaining = size
    expected = digest
  }

  mutating func consume(_ bytes: UnsafeRawBufferPointer) -> Int? {
    guard remaining > 0 else { return 0 }
    let count = min(bytes.count, Int(remaining))
    hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[..<count]))
    remaining -= Int64(count)
    if remaining == 0 && hash.finalize() != expected { return nil }
    return count
  }

  mutating func suffix(_ bytes: Data, savedCopy: Bool) throws -> Data {
    guard let skip = bytes.withUnsafeBytes({ consume($0) }) else {
      if savedCopy {
        throw Failure(
          L(
            "A parte salva difere do arquivo no servidor. Confira a origem e escolha outro nome para salvar a nova versão."
          ), 412)
      }
      throw Failure(L("Arquivo modificado durante a cópia."), 412)
    }
    return bytes.dropFirst(skip)
  }
}
