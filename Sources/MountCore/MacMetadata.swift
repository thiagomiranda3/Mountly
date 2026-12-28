import Foundation

/// Inspect names only. Never load a resource fork or read the user's tags.
package struct MacMetadata: OptionSet, Sendable {
  package let rawValue: UInt8
  package init(rawValue: UInt8) { self.rawValue = rawValue }
  package static let tags = Self(rawValue: 1)
  package static let resourceFork = Self(rawValue: 2)
  package static let attributes = Self(rawValue: 4)

  static func inspect(_ file: URL) throws -> Self {
    let error = Failure(
      L("Não foi possível verificar os atributos do Mac. Preserve o arquivo local."))
    let size = listxattr(file.path, nil, 0, XATTR_NOFOLLOW)
    guard size >= 0, size <= 1 << 20 else { throw error }
    guard size > 0 else { return [] }
    var buffer = [CChar](repeating: 0, count: size)
    let count = listxattr(file.path, &buffer, size, XATTR_NOFOLLOW)
    guard count == size, buffer.last == 0 else { throw error }
    var result = Self()
    for bytes in buffer.split(separator: 0) {
      switch String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self) {
      case "com.apple.metadata:_kMDItemUserTags": result.insert(.tags)
      case "com.apple.ResourceFork": result.insert(.resourceFork)
      default: result.insert(.attributes)
      }
    }
    return result
  }
}
