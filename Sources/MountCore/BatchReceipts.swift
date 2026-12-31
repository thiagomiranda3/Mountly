import CryptoKit
import Foundation

/// Receipt storage shared by S3 publication and WebDAV renames.
/// The ledger identifies observations, never commands to replay.
package enum BatchReceipts {
  static var damaged: Failure {
    Failure(L("O registro do lote está incompleto ou mudou. Preserve a pasta para revisão."), 412)
  }

  static func stamp(_ prefix: String, _ number: Int) -> Data {
    let text = prefix + String(number)
    return Data(SHA256.hash(data: Data(text.utf8)))
  }

  static func read<T: Decodable>(
    _ type: T.Type, _ name: String, in folder: URL, maximum: Int
  ) throws -> T {
    let url = folder.appendingPathComponent(name)
    guard let info = try FolderCopy.info(url), info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid(),
      let data = try? DiskState.read(
        type, from: url, maximumBytes: maximum, allowLegacy: { _ in false }),
      let end = try FolderCopy.info(url), CopyNode(info) == CopyNode(end),
      EditSession.Stamp(info) == EditSession.Stamp(end)
    else { throw damaged }
    return data
  }

  /// Only a valid, uninterrupted prefix of receipts counts. A process
  /// interrupted during append may leave a final short, unconfirmed record.
  static func acknowledged(
    in folder: URL, file: String, limit: Int, node: CopyNode, prefix: String
  ) throws -> Int {
    let url = folder.appendingPathComponent(file)
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { throw damaged }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == geteuid(), info.st_nlink == 1, info.st_size >= 0,
      info.st_size <= Int64(limit * 32),
      CopyNode(info).sameIdentity(as: node),
      try FolderCopy.info(url).map(CopyNode.init) == CopyNode(info)
    else { throw damaged }
    let count = Int(info.st_size) / 32
    var valid = 0
    while valid < count {
      try Task.checkCancellation()
      let n = min(512, count - valid)
      guard let stamps = try handle.readChunk(upToCount: n * 32), stamps.count == n * 32 else {
        throw damaged
      }
      try autoreleasepool {
        for i in 0..<n {
          guard stamps[(i * 32)..<((i + 1) * 32)] == stamp(prefix, valid + 1) else {
            throw damaged
          }
          valid += 1
        }
      }
    }
    var end = stat()
    guard fstat(fd, &end) == 0, EditSession.Stamp(end) == EditSession.Stamp(info),
      try FolderCopy.info(url).map(CopyNode.init) == CopyNode(info)
    else { throw damaged }
    return valid
  }

  package struct Summary: Sendable, Identifiable {
    package let id: URL
    package let date: Date
    package let recognized: Bool
    let node: CopyNode

    fileprivate init(_ folder: URL) throws {
      guard let info = try FolderCopy.info(folder) else { throw BatchReceipts.damaged }
      let created = info.st_birthtimespec
      date = Date(timeIntervalSince1970: Double(created.tv_sec) + Double(created.tv_nsec) / 1e9)
      id = folder
      node = CopyNode(info)
      let name = folder.lastPathComponent
      recognized = info.st_mode & S_IFMT == S_IFDIR && UUID(uuidString: name)?.uuidString == name
    }
  }

  package struct HistoryPage: Sendable {
    package static let limit = 5
    package let records: [Summary]
    package let index: Int
    package let total: Int
    package var first: Int { total == 0 ? 0 : index * Self.limit + 1 }
    package var last: Int { index * Self.limit + records.count }
    #if DEBUG || MOUNTLY_BENCH
      @TaskLocal static var starting: (@Sendable () -> Void)?
    #endif
  }

  /// Only local directory metadata belongs on the overview. Read and
  /// validate the contents of a record when the user opens that record.
  package static func history(
    _ id: UUID, index: Int = 0, base: URL, isolation: isolated (any Actor)? = #isolation
  ) async throws -> HistoryPage {
    try await RecoveryIO.readCopy(isolation: isolation) {
      try historyOnFileQueue(id, index: index, base: base)
    }
  }

  static func historyOnFileQueue(_ id: UUID, index: Int, base: URL) throws -> HistoryPage {
    try Task.checkCancellation()
    #if DEBUG || MOUNTLY_BENCH
      HistoryPage.starting?()
    #endif
    let slice = try Journal.page(id, index: index, limit: HistoryPage.limit, base: base)
    let records = try slice.rows.map { folder in
      try Task.checkCancellation()
      return try Summary(folder)
    }
    try Task.checkCancellation()
    return HistoryPage(records: records, index: slice.index, total: slice.total)
  }
}
