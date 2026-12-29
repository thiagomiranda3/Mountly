import Foundation

extension S3BatchRecord {
  package struct Summary: Sendable, Identifiable {
    package let id: URL
    package let date: Date
    package let recognized: Bool
    fileprivate let node: CopyNode

    fileprivate init(_ folder: URL) throws {
      guard let info = try FolderCopy.info(folder) else { throw damaged }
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
  @concurrent package static func history(
    _ id: UUID, index: Int = 0, base: URL = root
  ) async throws -> HistoryPage {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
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

  /// A reused name does not move the selection to a different receipt.
  @concurrent package static func load(
    _ summary: Summary, profile: Profile, base: URL = root
  ) async throws -> S3BatchRecord {
    try Task.checkCancellation()
    guard summary.recognized, try FolderCopy.info(summary.id).map(CopyNode.init) == summary.node
    else { throw damaged }
    let record = try await load(summary.id, profile: profile, base: base)
    try Task.checkCancellation()
    guard record.node == summary.node else { throw damaged }
    return record
  }
}
