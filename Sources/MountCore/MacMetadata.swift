import CryptoKit
import Foundation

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
    // The AppleDouble record itself has no logical xattr stream on exFAT.
    case sidecar

    func list(_ buffer: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int {
      switch self {
      case .path(let file): listxattr(file.path, buffer, size, XATTR_NOFOLLOW)
      case .descriptor(let fd): flistxattr(fd, buffer, size, 0)
      case .sidecar: 0
      }
    }

    func read(
      _ name: String, _ buffer: UnsafeMutableRawPointer? = nil, _ size: Int = 0,
      _ offset: UInt32 = 0
    ) -> Int {
      switch self {
      case .path(let file): getxattr(file.path, name, buffer, size, offset, XATTR_NOFOLLOW)
      case .descriptor(let fd): fgetxattr(fd, name, buffer, size, offset, 0)
      case .sidecar: -1
      }
    }
  }

  #if DEBUG
    // nil covers the observation that the initial list was empty.
    @TaskLocal static var afterAttributeValue: (@Sendable (String?) throws -> Void)?
  #endif

  private static func confirmValue(
    _ file: Attributes, name: String, buffer: UnsafeMutableRawBufferPointer
  ) throws {
    let stable = try MacAttributeValue.confirm(buffer) { bytes in
      #if DEBUG
        try afterAttributeValue?(name)
      #endif
      try Task.checkCancellation()
      return file.read(name, bytes.baseAddress, bytes.count)
    }
    guard stable else { throw error }
  }

  private static func names(_ file: URL) throws -> [String] { try names(.path(file)) }

  private static func names(_ file: Attributes) throws -> [String] {
    guard let result = MacAttributeValue.names(file.list) else { throw error }
    return result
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

  func proof(_ file: URL) throws -> Data? {
    if !isEmpty { return try Self.signature(file) }
    guard Attributes.path(file).list(nil, 0) == 0 else { throw Self.error }
    return nil
  }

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

  static func verifiedSignature(from source: URL, to copy: URL, markingHidden: Bool = false)
    throws -> Data
  {
    try verifyCopy(from: .path(source), to: .path(copy), markingHidden: markingHidden)
  }

  @discardableResult
  private static func verifyCopy(
    from source: Attributes, to copy: Attributes, expected: Data? = nil, markingHidden: Bool = false
  ) throws -> Data {
    let original = try measure(source, markingHidden: markingHidden)
    guard expected == nil || original.full == expected else { throw error }
    let saved = try measure(copy, quarantine: original.hasQuarantine ? .include : .allowAddition)
    guard original.full == saved.comparison else { throw error }
    return saved.full
  }

  static func signature(_ file: URL, allowingAddedQuarantine: Bool = false) throws -> Data {
    try measure(.path(file), quarantine: allowingAddedQuarantine ? .skip : .include).comparison
  }

  static func signature(descriptor: Int32) throws -> Data {
    try measure(.descriptor(descriptor)).full
  }

  static func convertedSidecar(_ file: URL, hidden: Bool) throws -> Data {
    try verifyCopy(from: .sidecar, to: .path(file), markingHidden: hidden)
  }

  private enum Quarantine { case include, skip, allowAddition }

  /// Fork the digest only at an added quarantine attribute. Both checks
  /// then use the very same bytes, even for a multi-GiB resource fork.
  private static func measure(
    _ file: Attributes, quarantine: Quarantine = .include, markingHidden: Bool = false
  ) throws -> (full: Data, comparison: Data, hasQuarantine: Bool) {
    // chflags(UF_HIDDEN) on HFSX also writes kIsInvisible in FinderInfo.
    // Project just that bit on the exFAT source, never on the destination.
    // The ordinary, unmodified proof protects every byte after remount.
    let finder = "com.apple.FinderInfo"
    func sorted(_ names: [String]) -> [String] {
      names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
    let actual = try sorted(names(file))
    let create = markingHidden && !actual.contains(finder)
    let keys = create ? sorted(actual + [finder]) : actual
    var hash = SHA256()
    var full: SHA256?
    for name in keys {
      let special = name == "com.apple.quarantine"
      if special && quarantine == .skip { continue }
      let added = special && quarantine == .allowAddition
      if added { full = hash }
      func update(_ bytes: UnsafeRawBufferPointer) {
        if !added { hash.update(bufferPointer: bytes) }
        full?.update(bufferPointer: bytes)
      }
      try Task.checkCancellation()
      let adding = create && name == finder
      let length = adding ? 32 : file.read(name)
      if markingHidden && name == finder && length != 32 { throw error }
      let fork = name == "com.apple.ResourceFork"
      guard length >= 0, length <= (fork ? Int(UInt32.max) : 16 << 20) else { throw error }
      Data(name.utf8).withUnsafeBytes(update)
      withUnsafeBytes(of: UInt8(0), update)
      withUnsafeBytes(of: UInt64(length).bigEndian, update)
      if adding {
        var bytes = Data(repeating: 0, count: 32)
        bytes[8] = 0x40
        bytes.withUnsafeBytes(update)
        continue
      }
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
          // The resource fork is a separate, potentially multi-GiB
          // stream, already checked end to end against its counterpart.
          if !fork { try confirmValue(file, name: name, buffer: buffer) }
          if markingHidden && name == finder { buffer[8] |= 0x40 }
          update(UnsafeRawBufferPointer(rebasing: buffer[..<n]))
          offset += n
        }
      }
      guard file.read(name) == length else { throw error }
    }
    if keys.isEmpty {
      #if DEBUG
        try afterAttributeValue?(nil)
      #endif
      guard file.list(nil, 0) == 0 else { throw error }
    } else {
      guard try sorted(names(file)).map({ Data($0.utf8) }) == actual.map({ Data($0.utf8) })
      else { throw error }
    }
    let compared = Data(hash.finalize())
    let saved = full.map { Data($0.finalize()) } ?? compared
    return (saved, compared, keys.contains("com.apple.quarantine"))
  }
}
