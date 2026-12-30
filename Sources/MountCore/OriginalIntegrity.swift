import CryptoKit
import Foundation

/// Immutable originals may back sectors of several edited files. Check the
/// exact bytes being served, with bounded work for a random sector read.
enum OriginalIntegrity {
  static let blockSize = 256 << 10
  private static let attribute = "io.github.thiagomiranda3.Mountly.original-sha256"
  private static var damaged: Failure {
    Failure(L("O original local está incompleto ou corrompido. Preserve a pasta de edição."))
  }

  private static func marker(_ file: FileHandle) throws -> Data? {
    var bytes = Data(count: 32)
    let n = bytes.withUnsafeMutableBytes {
      fgetxattr(file.fileDescriptor, attribute, $0.baseAddress, $0.count, 0, 0)
    }
    if n == -1 && errno == ENOATTR { return nil }
    guard n == bytes.count else { throw damaged }
    return bytes
  }

  private static func key(_ url: URL, size: Int64, hash: Data) -> Data {
    var input = Data((url.lastPathComponent + "/" + String(size) + "/").utf8)
    input.append(hash)
    return Data(SHA256.hash(data: input))
  }

  private static func block(_ data: Data, index: Int64, marker: Data) -> Data {
    var hash = SHA256()
    hash.update(data: marker)
    withUnsafeBytes(of: index.littleEndian) { hash.update(bufferPointer: $0) }
    hash.update(data: data)
    return Data(hash.finalize())
  }

  private static func openFile(
    _ url: URL, size: Int64, in directory: Int32? = nil
  ) throws -> FileHandle {
    let name = directory == nil ? url.path : url.lastPathComponent
    let fd = openat(directory ?? AT_FDCWD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw damaged }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
      throw damaged
    }
    return file
  }

  /// A cheap inventory hint for Finder. Never use this for data access or to
  /// authorize an upload. Reads still verify the requested blocks in full.
  static func present(_ url: URL, size: Int64) -> Bool {
    guard size > 0, let file = try? openFile(url, size: size) else { return false }
    defer { try? file.close() }
    guard (try? marker(file)) != nil else { return false }
    if size > blockSize {
      let blocks = (size - 1) / Int64(blockSize) + 1
      guard let table = try? openFile(url.appendingPathExtension("blocks"), size: blocks * 32)
      else { return false }
      try? table.close()
    }
    return true
  }

  /// Installation and an explicit offline audit consume the exact same
  /// block boundaries. The caller owns the freshly opened descriptor.
  private static func hashBlocks(
    _ file: FileHandle, size: Int64, visit: (Data, Int64) throws -> Void
  ) throws -> Data {
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < size {
      try Task.checkCancellation()
      let count = min(blockSize, Int(size - offset))
      guard let data = try file.readChunk(upToCount: count), data.count == count else {
        throw damaged
      }
      hash.update(data: data)
      try visit(data, offset)
      offset += Int64(count)
    }
    try Task.checkCancellation()
    return Data(hash.finalize())
  }

  /// A matching file digest is not enough for a random read. A corrupt
  /// table would also prevent the disk from serving the corresponding sector.
  /// Check both in one pass without consulting or repairing the remote.
  static func audit(
    _ url: URL, in directory: Int32, observed: stat, progress: (Int) throws -> Void
  ) throws {
    _ = try verifiedBytes(url, in: directory, observed: observed) { try progress($0.count) }
  }

  /// Stream into a private staging file. The consumer must keep its output
  /// unpublished until the complete original and the table both pass.
  static func verifiedBytes(
    _ url: URL, in directory: Int32, observed: stat, consume: (Data) throws -> Void
  ) throws -> Data {
    try readSealedFile(url, in: directory, observed: observed) { file, size, signature in
      let tableURL = url.appendingPathExtension("blocks")
      let table: FileHandle?
      if size > blockSize {
        let blocks = (size - 1) / Int64(blockSize) + 1
        table = try openFile(tableURL, size: blocks * 32, in: directory)
      } else {
        table = nil
      }
      defer { try? table?.close() }
      let tableBefore = try table.map { try CopyStamp($0.fileDescriptor) }
      let hash = try hashBlocks(file, size: size) { data, offset in
        if let table {
          guard try table.readChunk(upToCount: 32) == block(data, index: offset, marker: signature)
          else { throw damaged }
        }
        try consume(data)
      }
      if let table, let tableBefore {
        guard try CopyStamp(table.fileDescriptor) == tableBefore,
          try CopyStamp(at: tableURL.lastPathComponent, in: directory) == tableBefore
        else { throw damaged }
      }
      return hash
    }
  }

  /// Only for an explicit, individual export after a failed audit. The
  /// sector table is not a source of authority for this read. Verify
  /// the entire payload before creating a destination, then check it again
  /// while copying. Never authorize a partial read, repair, or upload.
  static func recoveryBytes(
    _ url: URL, in directory: Int32, observed: stat, consume: (Data) throws -> Void
  ) throws -> Data {
    guard observed.st_size > blockSize else { throw damaged }
    return try readSealedFile(url, in: directory, observed: observed) { file, size, _ in
      try hashBlocks(file, size: size) { data, _ in try consume(data) }
    }
  }

  private static func readSealedFile(
    _ url: URL, in directory: Int32, observed: stat,
    calculate: (FileHandle, Int64, Data) throws -> Data
  ) throws -> Data {
    let before = try CopyStamp(observed)
    let size = before.modified.bytes
    guard size > 0 else { throw damaged }
    let file = try openFile(url, size: size, in: directory)
    defer { try? file.close() }
    guard try CopyStamp(file.fileDescriptor) == before, let signature = try marker(file) else {
      throw damaged
    }
    let hash = try calculate(file, size, signature)
    guard key(url, size: size, hash: hash) == signature,
      try marker(file) == signature,
      try CopyStamp(file.fileDescriptor) == before,
      try CopyStamp(at: url.lastPathComponent, in: directory) == before
    else { throw damaged }
    return hash
  }

  /// Prepare the checks before making the original visible. Producers hold
  /// the session lock. An orphaned block table can be replaced after a crash.
  static func install(_ source: URL, as dest: URL, size: Int64, expected: Data) throws {
    let file = try openFile(source, size: size)
    defer { try? file.close() }
    var info = stat()
    guard lstat(dest.path, &info) != 0 && errno == ENOENT else { throw damaged }
    let signature = key(dest, size: size, hash: expected)
    let temporary = source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    var table: FileHandle?
    defer {
      if let table {
        try? table.close()
        unlink(temporary.path)
      }
    }
    if size > blockSize {
      let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      guard fd >= 0 else { throw damaged }
      table = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    let hash = try hashBlocks(file, size: size) { data, offset in
      try table?.write(contentsOf: block(data, index: offset, marker: signature))
    }
    guard hash == expected else { throw damaged }
    let result = signature.withUnsafeBytes {
      fsetxattr(file.fileDescriptor, attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
    }
    guard result == 0 else { throw damaged }
    try file.synchronize()
    if let table {
      try table.synchronize()
      guard rename(temporary.path, dest.appendingPathExtension("blocks").path) == 0 else {
        throw damaged
      }
    }
    guard renamex_np(source.path, dest.path, UInt32(RENAME_EXCL)) == 0 else { throw damaged }
  }

  static func read(_ file: FileHandle, url: URL, size: Int64, offset: Int, count: Int, sealed: Bool)
    throws
    -> Data
  {
    guard offset >= 0, offset <= size, count >= 0, count <= Int(size) - offset else {
      throw damaged
    }
    var info = stat()
    guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size == size
    else { throw damaged }
    guard let signature = try marker(file) else {
      guard !sealed else { throw damaged }
      try file.seek(toOffset: UInt64(offset))
      guard let bytes = try file.readChunk(upToCount: count), bytes.count == count else { throw damaged }
      return bytes
    }
    let first = offset / blockSize
    var pos = first * blockSize
    let end = offset + count
    let table: FileHandle?
    if size > blockSize {
      let blocks = (size - 1) / Int64(blockSize) + 1
      table = try openFile(url.appendingPathExtension("blocks"), size: blocks * 32)
      try table?.seek(toOffset: UInt64(first * 32))
    } else {
      table = nil
    }
    defer { try? table?.close() }
    try file.seek(toOffset: UInt64(pos))
    var result = Data()
    while pos < end {
      try Task.checkCancellation()
      let n = min(blockSize, Int(size) - pos)
      guard let data = try file.readChunk(upToCount: n), data.count == n else { throw damaged }
      if let table {
        guard try table.readChunk(upToCount: 32) == block(data, index: Int64(pos), marker: signature)
        else { throw damaged }
      } else {
        guard key(url, size: size, hash: Data(SHA256.hash(data: data))) == signature else {
          throw damaged
        }
      }
      if pos == offset && n == count { return data }
      if result.isEmpty { result.reserveCapacity(count) }
      result.append(data[max(0, offset - pos)..<min(n, end - pos)])
      pos += n
    }
    return result
  }

  static func digest(_ url: URL, size: Int64, sealed: Bool) throws -> Data {
    let file = try openFile(url, size: size)
    defer { try? file.close() }
    var hash = SHA256()
    var offset = 0
    while offset < size {
      try Task.checkCancellation()
      let n = min(1 << 20, Int(size) - offset)
      guard let data = try file.readChunk(upToCount: n), data.count == n else { throw damaged }
      hash.update(data: data)
      offset += n
    }
    let value = Data(hash.finalize())
    let signature = try marker(file)
    if (sealed || signature != nil) && key(url, size: size, hash: value) != signature {
      throw damaged
    }
    return value
  }
}
