import CryptoKit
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

  // Keep the directory membership separate from the byte receipts.
  // Only visited directories can appear here, never a local draft.
  struct Manifest: Sendable {
    struct Member: Sendable {
      let name: String
      let file: Int?
    }
    let plan: FolderSnapshot
    let groups: [String: [String: Member]]

    func check(_ listing: [Entry], in folder: String) throws {
      guard listing.count <= 200_000, let members = groups[folder] else {
        throw OfflineServerCopy.changed
      }
      try ExFAT.validate(listing, in: folder)
      var found = 0
      for entry in listing {
        try Task.checkCancellation()
        guard let member = members[TransferPreview.folded(entry.name)] else { continue }
        guard member.name.utf8.elementsEqual(entry.name.utf8) else {
          throw OfflineServerCopy.changed
        }
        if let index = member.file {
          guard entry == plan.files[index].entry else {
            throw OfflineServerCopy.changed(at: plan.files[index].relative)
          }
        } else if !entry.directory {
          throw OfflineServerCopy.changed
        }
        found += 1
      }
      guard found == members.count else { throw OfflineServerCopy.changed }
    }
  }

  func manifest(_ storage: Storage, to destination: URL) throws -> Manifest {
    try validate(storage)
    var plan = FolderSnapshot()
    var groups = [String: [String: Manifest.Member]]()
    var identity = SHA256()
    func bind(_ value: String) {
      identity.update(data: Data(value.utf8))
      identity.update(data: Data([0]))
    }
    bind("Mountly-offline-differences-1")
    bind(storage.profile.recoveryTarget(""))
    let target = destination.standardizedFileURL.path
    bind(target)
    let prefix = target.utf8.count
    for (index, file) in files.enumerated() {
      try Task.checkCancellation()
      try file.validate(storage)
      let path = file.path
      let parts = try pathParts(path)
      guard !parts.isEmpty, prefix + path.utf8.count < 900,
        parts.joined(separator: "/").utf8.elementsEqual(path.utf8),
        !file.entry.etag.utf8.contains(0)
      else { throw FolderCopy.conflict(path) }
      var parent = ""
      for (offset, name) in parts.enumerated() {
        let key = TransferPreview.folded(name)
        let isFile = offset == parts.count - 1
        let child = parent.appendingRemote(name)
        if let prior = groups[parent]?[key] {
          guard prior.file == nil, !isFile, prior.name.utf8.elementsEqual(name.utf8)
          else { throw FolderCopy.conflict(path) }
        } else {
          groups[parent, default: [:]][key] = .init(name: name, file: isFile ? index : nil)
          if !isFile {
            guard plan.directories.count <= 200_000 - files.count else {
              throw OfflineVersionReport.tooLarge
            }
            plan.directories.append(child)
          }
        }
        parent = child
      }
      plan.files.append(.init(relative: path, entry: file.entry))
      bind(path)
      bind(String(file.entry.size))
      bind(file.entry.etag)
      bind(String(file.entry.modified.timeIntervalSinceReferenceDate.bitPattern))
      bind(file.reviewedDigest?.base64EncodedString() ?? "")
    }
    plan.bytes = size
    plan.identity = Data(identity.finalize())
    return Manifest(plan: plan, groups: groups)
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
    let reviewedAt = control.pauseSequence
    let manifest = try manifest(storage, to: destination)
    if try FolderCopy.info(FolderCopy.staging(destination)) == nil {
      try Storage.requireLocalSpace(in: destination.deletingLastPathComponent(), bytes: size)
    }
    func confirm() async throws {
      while true {
        try await control.checkpoint()
        let sequence = control.pauseSequence
        try validate(storage)
        try approval.validate(storage, destination)
        let reader = storage.offlineReader(session: origin.generation)
        do {
          for path in manifest.plan.directories {
            guard try control.ready(since: sequence) else { throw DownloadPaused() }
            let items = try await DownloadControl.interruptibleRead(control) {
              try await reader.list(path)
            }
            try manifest.check(items, in: path)
          }
          try validate(storage)
          try approval.validate(storage, destination)
          if try control.ready(since: sequence) { return }
        } catch is DownloadPaused {
          // Resume from a complete manifest. The earlier answers may be stale.
          continue
        }
      }
    }
    try await confirm()
    try await storage.downloadBatch(
      manifest.plan, to: destination, control: control, approval: approval,
      session: origin.generation, reviewedAt: reviewedAt, differences: self,
      confirmPlan: confirm, progress: progress)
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
