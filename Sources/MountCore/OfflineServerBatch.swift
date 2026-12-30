import Foundation

/// A bounded choice from one report. A row without an exact exportable
/// file never becomes a recursive request, even if it describes a folder.
package struct OfflineServerBatch: Sendable {
  package let files: [OfflineServerCopy]
  private let origin: Storage.Session
  package let size: Int64
  package let estimatedBytes: Int64
  package let compared: Int
  package let omitted: Int
  package var count: Int { files.count }

  init?(rows: [OfflineVersionReport.Row], origin: Storage.Session) throws {
    guard rows.count <= 200_000 else { throw OfflineVersionReport.tooLarge }
    var files = [OfflineServerCopy]()
    var size: Int64 = 0
    var traffic: Int64 = 0
    var compared = 0
    for row in rows {
      try Task.checkCancellation()
      switch row.finding {
      case .changed, .added, .differentBytes: break
      case .unlisted, .spelling, .uncertain, .sameBytesNewVersion, .notPrepared, .unstable: continue
      }
      guard let file = row.serverCopy else { continue }
      guard row.path.utf8.elementsEqual(file.path.utf8), file.estimatedBytes <= Int64.max - traffic,
        file.size <= Int64.max - size
      else { return nil }
      size += file.size
      traffic += file.estimatedBytes
      if file.compared { compared += 1 }
      files.append(file)
    }
    guard files.count >= 2 else { return nil }
    self.files = files
    self.origin = origin
    self.size = size
    self.estimatedBytes = traffic
    self.compared = compared
    self.omitted = rows.count - files.count
  }

  fileprivate init(selected files: [OfflineServerCopy], choice: OfflineBatchChoice) {
    origin = choice.batch.origin
    self.files = files
    size = choice.size
    estimatedBytes = choice.estimatedBytes
    compared = choice.compared
    omitted = choice.batch.omitted + choice.batch.count - files.count
  }

  package func validate(_ storage: Storage) throws {
    try storage.checkSession(origin)
  }

  func manifest(_ storage: Storage, to destination: URL) throws -> OfflineExportManifest {
    try validate(storage)
    return try OfflineExportManifest(files, from: storage, to: destination)
  }
}

extension OfflineServerBatch {
  @concurrent package func save(
    from storage: Storage, to destination: URL, approval: CopyApproval,
    control: DownloadControl, progress: @escaping @Sendable (Int64, Int64) async -> Void
  ) async throws {
    try await control.checkpoint()
    try validate(storage)
    try approval.validate(storage, destination)
    guard storage.profile.kind.web || storage.profile.kind.usesRename else {
      throw OfflineServerCopy.changed
    }
    guard destination.isFileURL, try FolderCopy.info(destination) == nil else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    let manifest = try manifest(storage, to: destination)
    if try FolderCopy.info(FolderCopy.staging(destination)) == nil {
      try Storage.requireLocalSpace(in: destination.deletingLastPathComponent(), bytes: size)
    }
    func confirm(_ sequence: UInt64?) async throws -> UInt64 {
      try await manifest.confirm(storage, control: control, during: sequence) {
        try approval.validate(storage, destination)
      }
    }
    let reviewedAt = try await confirm(nil)
    try await storage.downloadBatch(
      manifest.plan, to: destination, control: control, approval: approval,
      session: origin.generation, reviewedAt: reviewedAt, differences: self,
      confirmPlan: { _ = try await confirm($0) }, progress: progress)
  }
}

/// Retain the original report order even when a user toggles files on
/// different pages. Rendering or changing one row never walks the tree.
package struct OfflineBatchChoice: Sendable {
  package let batch: OfflineServerBatch
  private var all = true
  private var exceptions: Set<Int> = []
  package private(set) var count: Int
  package private(set) var size: Int64
  package private(set) var estimatedBytes: Int64
  package private(set) var compared: Int

  package init(_ batch: OfflineServerBatch) {
    self.batch = batch
    count = batch.count
    size = batch.size
    estimatedBytes = batch.estimatedBytes
    compared = batch.compared
  }

  package func includes(_ index: Int) -> Bool {
    batch.files.indices.contains(index) && (all != exceptions.contains(index))
  }

  package mutating func selectAll(_ enabled: Bool) {
    all = enabled
    exceptions = []
    count = enabled ? batch.count : 0
    size = enabled ? batch.size : 0
    estimatedBytes = enabled ? batch.estimatedBytes : 0
    compared = enabled ? batch.compared : 0
  }

  package mutating func set(_ index: Int, enabled: Bool) {
    guard batch.files.indices.contains(index), includes(index) != enabled else { return }
    if enabled == all { exceptions.remove(index) } else { exceptions.insert(index) }
    let change = enabled ? 1 : -1
    let file = batch.files[index]
    count += change
    size += Int64(change) * file.size
    estimatedBytes += Int64(change) * file.estimatedBytes
    if file.compared { compared += change }
  }

  func selected() throws -> OfflineServerBatch {
    try Task.checkCancellation()
    guard count > 0 else { throw Failure(L("Selecione ao menos um arquivo.")) }
    if count == batch.count { return batch }
    var files = [OfflineServerCopy]()
    files.reserveCapacity(count)
    if !all && count <= batch.count / 16 {
      // A handful of items in a very large report should not require a
      // scan of the thousands of unchecked paths. Preserve report order.
      for index in exceptions.sorted() {
        try Task.checkCancellation()
        files.append(batch.files[index])
      }
    } else {
      for index in batch.files.indices {
        if index.isMultiple(of: 256) { try Task.checkCancellation() }
        if includes(index) { files.append(batch.files[index]) }
      }
    }
    guard files.count == count else { throw OfflineServerCopy.changed }
    return OfflineServerBatch(selected: files, choice: self)
  }

  @concurrent package func save(
    from storage: Storage, to destination: URL, approval: CopyApproval,
    control: DownloadControl, progress: @escaping @Sendable (Int64, Int64) async -> Void
  ) async throws {
    try await control.checkpoint()
    try batch.validate(storage)
    try await selected().save(
      from: storage, to: destination, approval: approval, control: control, progress: progress)
  }
}
