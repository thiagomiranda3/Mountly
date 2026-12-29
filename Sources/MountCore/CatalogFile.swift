import CryptoKit
import Foundation

/// Only the builder appends. Image reads use positional I/O, and check the
/// entire slice against a digest that never leaves memory before returning bytes.
final class CatalogFile: Sendable {
  struct Slice: Sendable {
    let offset: UInt64
    let size: Int
    let digest: SHA256.Digest
  }
  private let handle: FileHandle
  private let keepFree: Int64
  private let limit: Int
  static var damaged: Failure {
    Failure(L("O índice temporário foi alterado. Remonte o volume."), 502)
  }
  static var full: Failure {
    Failure(L("Não há espaço suficiente para o índice temporário."), 507)
  }

  init(keepFree: Int64, limit: Int = 1 << 30) throws {
    self.keepFree = max(1 << 30, keepFree)
    self.limit = limit
    let name = URL.temporaryDirectory.appendingPathComponent("Mountly-" + UUID().uuidString).path
    let fd = Darwin.open(name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Self.full }
    handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard unlink(name) == 0 else { throw Self.full }
    try checkSpace()
  }

  var byteCount: UInt64 { get throws { try handle.offset() } }

  func checkSpace() throws {
    var fs = statfs()
    guard fstatfs(handle.fileDescriptor, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
      fs.f_bsize > 0, fs.f_bavail > 0,
      UInt64(fs.f_bavail) > (UInt64(keepFree) + (8 << 20)) / UInt64(fs.f_bsize)
    else { throw Self.full }
  }

  func append(_ data: Data) throws -> Slice {
    let offset = try handle.offset()
    guard offset <= UInt64(limit), data.count <= limit - Int(offset) else { throw Self.full }
    if Int(offset) >> 22 != (Int(offset) + data.count) >> 22 { try checkSpace() }
    let slice = Slice(offset: offset, size: data.count, digest: SHA256.hash(data: data))
    try handle.write(contentsOf: data)
    return slice
  }

  func read(_ slice: Slice) throws -> Data {
    var data = Data(count: slice.size)
    try data.withUnsafeMutableBytes { destination in
      guard let address = destination.baseAddress else { throw Self.damaged }
      var done = 0
      while done < slice.size {
        let n = pread(
          handle.fileDescriptor, address + done, slice.size - done,
          off_t(slice.offset) + off_t(done))
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Self.damaged }
        done += n
      }
    }
    guard SHA256.hash(data: data) == slice.digest else { throw Self.damaged }
    return data
  }

  #if DEBUG
    func damageForTesting(_ slice: Slice) throws {
      var bytes = try read(slice)
      bytes[0] ^= 1
      guard
        bytes.withUnsafeBytes({
          pwrite(handle.fileDescriptor, $0.baseAddress, 1, off_t(slice.offset))
        }) == 1
      else { throw Self.full }
    }
  #endif
}

/// A process-local page, never an interchange or persistence format. Keep
/// UTF-8 byte spelling and timestamps exact, including decomposed S3 keys.
enum CatalogCodec {
  static let pageSize = 256
  static func pack(_ entries: [Entry]) throws -> Data {
    guard !entries.isEmpty, entries.count <= pageSize else { throw CatalogFile.damaged }
    var data = Data()
    data.reserveCapacity(entries.count * 96)
    func put<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    for item in entries {
      guard item.name.utf8.count <= 1024, item.etag.utf8.count <= 4096,
        item.size >= 0, item.modified.timeIntervalSinceReferenceDate.isFinite
      else { throw Failure(L("Listagem incompleta ou ambígua.")) }
      put(UInt16(item.name.utf8.count))
      put(UInt16(item.etag.utf8.count))
      put(item.directory ? Int64(-1) : item.size)
      put(item.modified.timeIntervalSinceReferenceDate.bitPattern)
      data.append(contentsOf: item.name.utf8)
      data.append(contentsOf: item.etag.utf8)
    }
    return data
  }

  static func unpack(_ data: Data, count: Int) throws -> [Entry] {
    guard (1...pageSize).contains(count) else { throw CatalogFile.damaged }
    return try data.withUnsafeBytes { bytes -> [Entry] in
      var items = [Entry]()
      items.reserveCapacity(count)
      var i = 0
      for _ in 0..<count {
        guard bytes.count - i >= 20 else { throw CatalogFile.damaged }
        let nameEnd =
          i + 20 + Int(bytes.loadUnaligned(fromByteOffset: i, as: UInt16.self).littleEndian)
        let end =
          nameEnd + Int(bytes.loadUnaligned(fromByteOffset: i + 2, as: UInt16.self).littleEndian)
        let size = bytes.loadUnaligned(fromByteOffset: i + 4, as: Int64.self).littleEndian
        let bits = bytes.loadUnaligned(fromByteOffset: i + 12, as: UInt64.self).littleEndian
        let seconds = Double(bitPattern: bits)
        guard size >= -1, seconds.isFinite, end <= bytes.count, nameEnd > i + 20,
          let name = String(validating: bytes[(i + 20)..<nameEnd], as: UTF8.self),
          let etag = String(validating: bytes[nameEnd..<end], as: UTF8.self)
        else { throw CatalogFile.damaged }
        items.append(
          Entry(
            name: name, directory: size < 0, size: max(0, size),
            modified: Date(timeIntervalSinceReferenceDate: seconds), etag: etag))
        i = end
      }
      guard i == bytes.count else { throw CatalogFile.damaged }
      return items
    }
  }
}
