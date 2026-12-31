import Foundation
import CryptoKit

/// Listing inspects names only. Explicit review and recovery also bind the attribute bytes.
package struct MacMetadata: OptionSet, Sendable {
  package let rawValue: UInt8
  package init(rawValue: UInt8) { self.rawValue = rawValue }
  package static let tags = Self(rawValue: 1)
  package static let resourceFork = Self(rawValue: 2)
  package static let attributes = Self(rawValue: 4)

  static func checkDocument(_ url: URL, folder: Bool) throws {
    var item = url
    item.removeAllCachedResourceValues()
    let flags = try item.resourceValues(forKeys: folder ? [.isPackageKey] : [.isAliasFileKey])
    guard
      folder
        ? flags.isPackage == false && !DiskEvents.packageName(url.lastPathComponent)
        : flags.isAliasFile == false
    else {
      throw Failure(
        L("Para guardar um pacote ou alias, comprima-o no Finder e selecione o arquivo ZIP."))
    }
  }

  private static var error: Failure {
    Failure(L("Não foi possível verificar os atributos do Mac. Preserve o arquivo local."))
  }
  private enum Attributes {
    case path(URL)
    case descriptor(Int32)

    func list(_ buffer: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int {
      switch self {
      case let .path(file): listxattr(file.path, buffer, size, XATTR_NOFOLLOW)
      case let .descriptor(fd): flistxattr(fd, buffer, size, 0)
      }
    }

    func read(
      _ name: String, _ buffer: UnsafeMutableRawPointer? = nil, _ size: Int = 0,
      _ offset: UInt32 = 0
    ) -> Int {
      switch self {
      case let .path(file): getxattr(file.path, name, buffer, size, offset, XATTR_NOFOLLOW)
      case let .descriptor(fd): fgetxattr(fd, name, buffer, size, offset, 0)
      }
    }
  }

  private static func names(_ file: URL) throws -> [String] { try names(.path(file)) }

  private static func names(_ file: Attributes) throws -> [String] {
    let size = file.list(nil, 0)
    guard size >= 0, size <= 1 << 20 else { throw error }
    guard size > 0 else { return [] }
    var buffer = [CChar](repeating: 0, count: size)
    let count = file.list(&buffer, size)
    guard count == size, buffer.last == 0 else { throw error }
    return try buffer.split(separator: 0).map { bytes in
      guard let name = String(validating: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      else { throw error }
      return name
    }
  }

  /// Resource forks can exceed the size of the data fork. Account for
  /// them before allocating any archive work files, without reading them.
  static func archiveBytes(_ file: URL, payload: Int64) throws -> Int64 {
    var total = payload
    guard total >= 0 else { throw error }
    for name in try names(file) {
      let size = getxattr(file.path, name, nil, 0, 0, XATTR_NOFOLLOW)
      guard size >= 0, Int64(size) <= Int64.max - total else { throw error }
      total += Int64(size)
    }
    return total
  }

  static func inspect(_ file: URL) throws -> Self {
    var result = Self()
    for name in try names(file) {
      switch name {
      case "com.apple.metadata:_kMDItemUserTags": result.insert(.tags)
      case "com.apple.ResourceFork": result.insert(.resourceFork)
      default: result.insert(.attributes)
      }
    }
    return result
  }

  func proof(_ file: URL) throws -> Data? { isEmpty ? nil : try Self.signature(file) }

  // Bind the exact attribute names, lengths and values, never log their
  // contents. macOS supports positional xattr reads for the resource fork.
  /// macOS can attach quarantine when copying from a mounted disk.
  /// Keep it on disk and in the stored proof. Permit only an *addition*
  /// while comparing the source with the freshly staged destination.
  static func verifyCopy(from source: URL, to copy: URL) throws {
    try verifyCopy(from: .path(source), to: .path(copy))
  }

  static func verifyCopy(from source: Int32, to copy: Int32, expected: Data? = nil) throws {
    try verifyCopy(from: .descriptor(source), to: .descriptor(copy), expected: expected)
  }

  private static func verifyCopy(
    from source: Attributes, to copy: Attributes, expected: Data? = nil
  )
    throws
  {
    let sourceKeys = try names(source)
    let extra = !sourceKeys.contains("com.apple.quarantine")
    let actual = try signature(source)
    guard expected == nil || actual == expected,
      try actual == signature(copy, allowingAddedQuarantine: extra)
    else {
      throw error
    }
  }

  static func signature(_ file: URL, allowingAddedQuarantine: Bool = false) throws -> Data {
    try signature(.path(file), allowingAddedQuarantine: allowingAddedQuarantine)
  }

  static func signature(descriptor: Int32) throws -> Data {
    try signature(.descriptor(descriptor))
  }

  private static func signature(_ file: Attributes, allowingAddedQuarantine: Bool = false) throws
    -> Data
  {
    func list() throws -> [String] {
      try names(file).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
    let keys = try list()
    var hash = SHA256()
    for name in keys {
      if allowingAddedQuarantine && name == "com.apple.quarantine" { continue }
      try Task.checkCancellation()
      let length = file.read(name)
      let fork = name == "com.apple.ResourceFork"
      guard length >= 0, length <= (fork ? Int(UInt32.max) : 16 << 20) else { throw error }
      hash.update(data: Data(name.utf8))
      hash.update(data: Data([0]))
      withUnsafeBytes(of: UInt64(length).bigEndian) { hash.update(bufferPointer: $0) }
      if length > 0 {
        let buffer = UnsafeMutableRawBufferPointer.allocate(
          byteCount: fork ? min(1 << 20, length) : length, alignment: 64)
        defer { buffer.deallocate() }
        var offset = 0
        while offset < length {
          try Task.checkCancellation()
          let count = min(length - offset, buffer.count)
          let n = file.read(name, buffer.baseAddress, count, UInt32(offset))
          guard n == count else { throw error }
          hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<n]))
          offset += n
        }
      }
      guard file.read(name) == length else { throw error }
    }
    if !keys.isEmpty {
      guard try list().map({ Data($0.utf8) }) == keys.map({ Data($0.utf8) }) else { throw error }
    }
    return Data(hash.finalize())
  }
}
