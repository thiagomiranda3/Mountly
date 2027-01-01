import Foundation

/// Only re-encode recognized Finder tag names and colors. Never unpack
/// arbitrary attributes onto the recovered file. The original AppleDouble
/// remains a separate, verified file even if its format is unfamiliar.
struct RecoveredFinderTags: Sendable {
  static let key = "com.apple.metadata:_kMDItemUserTags"
  static let limit = 64 * 1024
  private let value: Data

  private static func validTag(_ tag: String) -> Bool {
    let parts = tag.utf8.split(separator: 10, omittingEmptySubsequences: false)
    guard let name = parts.first, (1...255).contains(name.count), parts.count <= 2,
      String(decoding: name, as: UTF8.self).rangeOfCharacter(from: .controlCharacters) == nil
    else { return false }
    if parts.count == 2 {
      guard parts[1].count == 1, let number = parts[1].first, (48...55).contains(number) else {
        return false
      }
    }
    return true
  }

  private init?(_ data: Data) {
    guard data.count <= 16 * 1024, data.starts(with: "bplist00".utf8),
      let tags = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        as? [String],
      (1...128).contains(tags.count), tags.allSatisfy(Self.validTag),
      let encoded = try? PropertyListSerialization.data(
        fromPropertyList: tags, format: .binary, options: 0),
      encoded.count <= 16 * 1024
    else { return nil }
    value = encoded
  }

  /// Inspect only the attribute table of a pinned, verified copy.
  /// A resource fork can be many GiB. Never load it to find a tag.
  static func read(_ fd: Int32) throws -> Self? {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
      throw FinderDocumentReceipt.invalid
    }
    // Native extended attributes only. On FAT a write can create a
    // second sidecar which is outside the two-file inventory.
    var fs = statfs()
    guard fstatfs(fd, &fs) == 0 else { throw ExportFile.ioError() }
    let name = withUnsafeBytes(of: fs.f_fstypename) {
      String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    guard name == "apfs" || name == "hfs", info.st_size >= 120 else { return nil }
    var data = Data(count: min(limit, Int(info.st_size)))
    let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
    guard count == data.count else { throw FinderDocumentReceipt.invalid }
    return decode(data, size: info.st_size)
  }

  static func decode(_ header: Data, size: Int64) -> Self? {
    guard (120...limit).contains(header.count), FinderAtomicCompanion.recognizes(header, size: size)
    else { return nil }
    let b = [UInt8](header)
    func u32(_ i: Int) -> Int {
      Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
    }
    let length = u32(42)
    let start = u32(96)
    let end = start + u32(100)
    let count = Int(b[118]) << 8 | Int(b[119])
    guard u32(84) == 0x4154_5452, length <= b.count, u32(92) == length,
      (1...128).contains(count), b[104..<118].allSatisfy({ $0 == 0 }),
      start >= 120, end <= length
    else { return nil }
    var cursor = 120
    var next = start
    var names = Set<String>()
    var tags: Range<Int>?
    for _ in 0..<count {
      guard cursor + 11 <= start, u32(cursor) == next, b[cursor + 8] == 0, b[cursor + 9] == 0
      else { return nil }
      let size = u32(cursor + 4)
      let first = cursor + 11
      let last = first + Int(b[cursor + 10])
      guard last > first + 1, last <= start, b[last - 1] == 0, size <= end - next,
        !b[first..<(last - 1)].contains(0),
        let name = String(bytes: b[first..<(last - 1)], encoding: .utf8),
        names.insert(name).inserted
      else { return nil }
      if name.utf8.elementsEqual(key.utf8) { tags = next..<(next + size) }
      next += size
      cursor = (last + 3) & ~3
    }
    guard cursor <= start, next == end, let tags else { return nil }
    return Self(Data(b[tags]))
  }

  func install(_ fd: Int32) throws {
    guard
      value.withUnsafeBytes({
        fsetxattr(fd, Self.key, $0.baseAddress, $0.count, 0, XATTR_CREATE)
      }) == 0
    else { throw ExportFile.ioError() }
  }

  func verify(_ fd: Int32) throws {
    var received = Data(count: value.count)
    let count = received.withUnsafeMutableBytes {
      fgetxattr(fd, Self.key, $0.baseAddress, $0.count, 0, 0)
    }
    guard count == value.count, received == value else { throw FinderDocumentReceipt.invalid }
  }
}
