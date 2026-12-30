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
    key(named: url.lastPathComponent, size: size, hash: hash)
  }

  private static func key(named name: String, size: Int64, hash: Data) -> Data {
    var input = Data((name + "/" + String(size) + "/").utf8)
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
    return try openRegular(name, size: size, in: directory ?? AT_FDCWD)
  }

  private static func openRegular(_ name: String, size: Int64, in directory: Int32) throws
    -> FileHandle
  {
    let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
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

  /// Create only a missing table. Never rewrite a damaged table or the
  /// original. The file stamp and the disk lease must survive preparation.
  static func rebuildTable(
    for url: URL, in directory: SelectedDirectory, expected: CopyStamp,
    progress: @Sendable (Double) -> Void,
    detached: @Sendable () async throws -> Void,
    validate: @Sendable () throws -> Void
  ) async throws {
    let fd = directory.handle.fileDescriptor
    let name = url.lastPathComponent
    let tableName = name + ".blocks"
    let size = expected.modified.bytes
    var info = stat()
    try directory.requireParent(of: url)
    if fstatat(fd, tableName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
      throw Failure(L("Já existe uma tabela de blocos. Confira a lista novamente."), 412)
    }
    guard errno == ENOENT else { throw damaged }
    guard size > blockSize, fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
      try CopyStamp(info) == expected
    else { throw damaged }
    try Storage.requireLocalSpace(
      in: url.deletingLastPathComponent(), bytes: ((size - 1) / Int64(blockSize) + 1) * 32)
    let table = try InstallationTable(for: url, size: size, folder: directory, requireNew: true)
    _ = try readSealedFile(url, in: fd, observed: info) { file, length, signature in
      try hashBlocks(file, size: length) { data, offset in
        try table.append(block(data, index: offset, marker: signature))
        progress(Double(offset + Int64(data.count)) / Double(length))
      }
    }
    try await detached()
    let installed = try table.commit {
      try validate()
      try directory.requireParent(of: url)
      guard try CopyStamp(at: name, in: fd) == expected else { throw damaged }
    }
    try RecoverySync.commit(fd)
    guard try CopyStamp(at: name, in: fd) == expected,
      try CopyStamp(at: tableName, in: fd) == installed
    else { throw damaged }
  }

  /// Prepare the checks before making the original visible. Producers hold
  /// the session lock. Never replace an existing table.
  /// A crash after the table rename can leave a valid sidecar without
  /// its original. Reuse it only after hashing all its bytes. An unrelated
  /// file, link or late installation is never replaced.
  private final class InstallationTable {
    let folder: SelectedDirectory
    let url: URL
    var name: String { url.lastPathComponent }
    private let length: Int64
    private let pending: CopyStage?
    private let existing: CopyStamp?
    private var hash = SHA256()
    private var buffer = Data()

    init(for url: URL, size: Int64, folder: SelectedDirectory, requireNew: Bool = false) throws {
      self.folder = folder
      let table = url.appendingPathExtension("blocks")
      self.url = table
      length = ((size - 1) / Int64(blockSize) + 1) * 32
      let fd = folder.handle.fileDescriptor
      var current = stat()
      if fstatat(fd, table.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0 {
        guard !requireNew else { throw damaged }
        let stamp = try CopyStamp(current)
        guard stamp.modified.bytes == length else { throw damaged }
        existing = stamp
        pending = nil
      } else {
        guard errno == ENOENT else { throw damaged }
        existing = nil
        let temp = url.deletingLastPathComponent().appending(path: UUID().uuidString)
        pending = try CopyStage(exclusive: temp, parent: folder.handle)
      }
    }

    deinit {
      if let pending, (try? CopyStamp(pending.file.fileDescriptor)) == pending.stamp {
        try? pending.stamp.remove(pending.url.lastPathComponent, in: folder.handle.fileDescriptor)
      }
    }

    func append(_ proof: Data) throws {
      hash.update(data: proof)
      guard pending != nil else { return }
      buffer.append(proof)
      if buffer.count >= 64 << 10 { try flush() }
    }

    private func flush() throws {
      if !buffer.isEmpty {
        try pending?.append(buffer)
        buffer.removeAll(keepingCapacity: true)
      }
    }

    func commit(beforePublish: () throws -> Void = {}) throws -> CopyStamp {
      try flush()
      let digest = Data(hash.finalize())
      let fd = folder.handle.fileDescriptor
      try folder.validate()
      if let existing {
        let file = try openFile(url, size: length, in: fd)
        defer { try? file.close() }
        guard
          try fileDigest(
            descriptor: file.fileDescriptor,
            accepting: { try CopyStamp($0) == existing }) == digest,
          try CopyStamp(at: name, in: fd) == existing
        else { throw damaged }
        return existing
      }
      guard let pending, pending.stamp.modified.bytes == length else { throw damaged }
      try pending.file.synchronize()
      let stamp = pending.stamp
      let from = pending.url.lastPathComponent
      guard
        try fileDigest(
          descriptor: pending.file.fileDescriptor,
          accepting: { try CopyStamp($0) == stamp }) == digest,
        try CopyStamp(at: from, in: fd) == stamp
      else { throw damaged }
      try beforePublish()
      try Task.checkCancellation()
      guard renameatx_np(fd, from, fd, name, UInt32(RENAME_EXCL)) == 0 else { throw damaged }
      let installed = try CopyStamp(pending.file.fileDescriptor)
      guard installed.node == stamp.node, installed.modified == stamp.modified,
        try CopyStamp(at: name, in: fd) == installed
      else { throw damaged }
      return installed
    }
  }

  #if DEBUG
    @TaskLocal static var beforeInstall: (@Sendable () throws -> Void)?
  #endif

  static func install(_ source: URL, as dest: URL, size: Int64, expected: Data) throws {
    let files = try Installer(
      from: source.deletingLastPathComponent(), to: dest.deletingLastPathComponent())
    try files.install(
      source.lastPathComponent, as: dest.lastPathComponent, size: size, expected: expected)
  }

  /// Reuse two pinned directories within a single verified batch. The
  /// session never holds these across a download, a pause or an idle mount.
  struct Installer {
    private let from: SelectedDirectory
    private let to: SelectedDirectory
    private let target: URL

    init(from parent: URL, to target: URL) throws {
      self.target = target
      from = try SelectedDirectory(parent, owned: true)
      to =
        try parent.path.utf8.elementsEqual(target.path.utf8)
        ? from : SelectedDirectory(target, owned: true)
    }

    func install(_ name: String, as final: String, size: Int64, expected: Data) throws {
      guard size >= 0, expected.count == 32 else { throw damaged }
      let src = from.handle.fileDescriptor
      let dst = to.handle.fileDescriptor
      guard validComponent(name) else { throw damaged }
      try to.requireFree(final)
      let file = try openRegular(name, size: size, in: src)
      defer { try? file.close() }
      let before = try CopyStamp(file.fileDescriptor)
      guard try CopyStamp(at: name, in: src) == before else { throw damaged }
      let signature = key(named: final, size: size, hash: expected)
      let table =
        size > blockSize
        ? try InstallationTable(for: target.appendingPathComponent(final), size: size, folder: to)
        : nil
      let hash = try hashBlocks(file, size: size) { data, offset in
        try table?.append(block(data, index: offset, marker: signature))
      }
      guard hash == expected else { throw damaged }
      #if DEBUG
        try beforeInstall?()
      #endif
      func validate(_ stamp: CopyStamp) throws {
        try Task.checkCancellation()
        try from.validate()
        if src != dst { try to.validate() }
        guard try CopyStamp(file.fileDescriptor) == stamp,
          try CopyStamp(at: name, in: src) == stamp
        else { throw damaged }
      }
      try validate(before)
      var proof: CopyStamp?
      if let table {
        try to.requireFree(final)
        proof = try table.commit()
        try validate(before)
      }
      let result = signature.withUnsafeBytes {
        fsetxattr(file.fileDescriptor, attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
      }
      guard result == 0 else { throw damaged }
      try file.synchronize()
      let sealed = try CopyStamp(file.fileDescriptor)
      guard sealed.node == before.node, sealed.modified == before.modified else { throw damaged }
      try validate(sealed)
      if let table, let proof {
        guard try CopyStamp(at: table.name, in: dst) == proof else { throw damaged }
      }
      guard renameatx_np(src, name, dst, final, UInt32(RENAME_EXCL)) == 0 else { throw damaged }
      let installed = try CopyStamp(file.fileDescriptor)
      guard installed.node == sealed.node, installed.modified == sealed.modified,
        try CopyStamp(at: final, in: dst) == installed
      else { throw damaged }
      try to.validate()
    }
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
