import CryptoKit
import Foundation

/// An on-demand snapshot of the initial bytes that can be recovered
/// without mounting the disk. Names and sizes are hints only. A selection
/// cannot authorize either an upload or a read from a different snapshot.
package struct StoredOriginals: Sendable {
  package struct Item: Identifiable, Sendable {
    package var id: String { path }
    package let path: String
    package let size: Int64
    fileprivate let scan: UUID
    fileprivate let stamp: CopyStamp?
  }

  /// Preserve all matches, not only one page. A later save must not
  /// reinterpret a search string or consult a newer catalog.
  package struct Selection: Sendable {
    package let filter: String
    package let count: Int
    package let bytes: Int64
    fileprivate let scan: UUID
    fileprivate let positions: [UInt32]?

    fileprivate func position(_ rank: Int) -> Int {
      positions.map { Int($0[rank]) } ?? rank
    }
  }

  package struct Page: Sendable {
    package let items: [Item]
    package let selection: Selection
    package var matches: Int { selection.count }
  }

  package let profile: UUID
  package let missing: Int
  package let incomplete: Int
  package var count: Int { files.count }
  package let bytes: Int64
  private let scan: UUID
  private let target: String
  private let seal: Data
  private let parents: Set<String>
  private let identity: StoredOriginalAccess.Identity
  private let folder: URL
  /// Keep the complete file identity only for objects that exist on disk.
  /// The revision and full display model are needed only on the visible page.
  private struct Record: Sendable {
    let path: String
    let index: UInt32?
  }
  private static let emptyDigest = Data(SHA256.hash(data: Data()))
  private let files: [Record]
  private let stamps: [CopyStamp]

  private func item(_ record: Record) -> Item {
    let stamp = record.index.map { stamps[Int($0)] }
    return Item(path: record.path, size: stamp?.modified.bytes ?? 0, scan: scan, stamp: stamp)
  }

  package func matches(_ current: Profile) -> Bool {
    profile == current.id && target == EditSession.diskTarget(current)
  }

  package static func read(_ profile: Profile) async throws -> Self {
    try await read(profile, in: EditSession.root)
  }

  static func read(_ profile: Profile, in base: URL) async throws -> Self {
    let id = profile.id
    let target = EditSession.diskTarget(profile)
    let folder = base.appendingPathComponent(id.uuidString, isDirectory: true)
    return try await RecoveryIO.transfer(for: id) {
      let access = try StoredOriginalAccess(folder)
      try await access.requireDetached()
      return try autoreleasepool {
        let (directories, seal) = try access.directories(target: target)
        return try Self(
          profile: id, target: target, access: access, directories: directories, seal: seal)
      }
    }
  }

  private init(
    profile: UUID, target: String, access: StoredOriginalAccess,
    directories: [LocalImage.Directory], seal: Data
  ) throws {
    let revision = UUID()
    var items = [Record]()
    var stamps = [CopyStamp]()
    var seen = Set<String>()
    var listed = Set<String>()
    var declared: Set<String> = [""]
    var missing = 0
    var incomplete = 0
    var bytes: Int64 = 0
    let invalid = Failure(L("O disco de edição não está disponível."))
    guard directories.count <= 4097 else { throw invalid }
    let total = directories.reduce(0) { $0 + $1.items.count }
    guard total <= 200_001 else { throw invalid }
    let sparse = try SparseOriginalNames(archive: access.archive, entries: total)
    for directory in directories where directory.path != "/" {
      try Task.checkCancellation()
      let path = directory.path
      guard try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8),
        listed.insert(path).inserted, directory.items.count <= 200_000 - seen.count
      else { throw invalid }
      for entry in directory.items {
        try Task.checkCancellation()
        let name = path.appendingRemote(entry.name)
        guard validComponent(entry.name), name.utf8.count <= 4096, seen.insert(name).inserted,
          entry.size >= 0
        else { throw invalid }
        if entry.directory {
          guard declared.insert(name).inserted else { throw invalid }
          continue
        }
        var index: UInt32?
        if entry.size > 0 {
          var info = stat()
          let key: String
          if let sparse {
            guard let name = sparse.candidate(name) else {
              missing += 1
              continue
            }
            key = name
          } else {
            key = EditSession.savedName(name)
          }
          if fstatat(access.descriptor, key, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { missing += 1 } else { incomplete += 1 }
            continue
          }
          guard let observed = try? CopyStamp(info),
            observed.node.device == access.identity.archive.device,
            observed.modified.bytes == entry.size
          else {
            incomplete += 1
            continue
          }
          index = UInt32(stamps.count)
          stamps.append(observed)
        }
        guard entry.size <= (16 << 40) - bytes else { throw invalid }
        bytes += entry.size
        items.append(Record(path: name, index: index))
      }
    }
    guard listed.count == declared.count else { throw invalid }
    for path in declared {
      guard let i = listed.firstIndex(of: path), listed[i].utf8.elementsEqual(path.utf8) else {
        throw invalid
      }
    }
    self.seal = seal
    parents = declared
    var comparisons = 0
    try items.sort { lhs, rhs in
      comparisons += 1
      if comparisons.isMultiple(of: 1024) { try Task.checkCancellation() }
      return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
    }
    try access.validate()
    self.profile = profile
    self.target = target
    folder = access.folder
    identity = access.identity
    files = items
    self.stamps = stamps
    scan = revision
    self.bytes = bytes
    self.missing = missing
    self.incomplete = incomplete
  }

  @concurrent package func page(matching filter: String, offset: Int = 0, limit: Int = 8)
    async throws -> Page
  {
    try Task.checkCancellation()
    let selection: Selection
    if filter.isEmpty {
      selection = Selection(
        filter: filter, count: files.count, bytes: bytes, scan: scan, positions: nil)
    } else {
      var positions = [UInt32]()
      var size: Int64 = 0
      for (index, file) in files.enumerated() {
        try Task.checkCancellation()
        guard autoreleasepool(invoking: { file.path.localizedCaseInsensitiveContains(filter) })
        else { continue }
        positions.append(UInt32(index))
        if let stored = file.index { size += stamps[Int(stored)].modified.bytes }
      }
      selection = Selection(
        filter: filter, count: positions.count, bytes: size, scan: scan, positions: positions)
    }
    return try page(of: selection, offset: offset, limit: limit)
  }

  package func page(of selection: Selection, offset: Int, limit: Int = 8) throws -> Page {
    try Task.checkCancellation()
    guard selection.scan == scan, offset >= 0, (1...64).contains(limit) else {
      throw CopyNode.changed
    }
    let first = min(selection.count, offset)
    let end = min(selection.count, first + limit)
    return Page(
      items: (first..<end).map { item(files[selection.position($0)]) }, selection: selection)
  }

  package func export(_ item: Item, to destination: URL, in parent: LocalCopyFolder) async throws {
    guard item.scan == scan else { throw CopyNode.changed }
    try await RecoveryIO.transfer(for: profile) {
      let access = try StoredOriginalAccess(folder, expected: identity)
      try await access.requireDetached()
      try parent.requireOutside(folder.deletingLastPathComponent())
      let target = try ExportFile(destination, in: parent)
      try copy(item, from: access, to: target)
    }
  }

  /// A verified read may have delivered a prefix before detecting a bad
  /// block. Only the final digest authorizes a copy or a positive result.
  private func verifiedRead(
    _ item: Item, from access: StoredOriginalAccess, consume: (Data) throws -> Void
  ) throws -> Data {
    guard let stamp = item.stamp else {
      guard item.size == 0 else { throw CopyNode.changed }
      return Self.emptyDigest
    }
    let file = EditSession.savedFile(access.archive, item.path)
    var info = stat()
    guard fstatat(access.descriptor, file.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
      try CopyStamp(info) == stamp
    else { throw CopyNode.changed }
    return try OriginalIntegrity.verifiedBytes(
      file, in: access.descriptor, observed: info, consume: consume)
  }

  private func copy(_ item: Item, from access: StoredOriginalAccess, to target: ExportFile) throws {
    let file = EditSession.savedFile(access.archive, item.path)
    var digest: Data?
    try target.publish(requiredBytes: item.size) { output, _ in
      try access.validate()
      digest = try verifiedRead(item, from: access) { block in
        try autoreleasepool { try output.write(contentsOf: block) }
      }
    } verify: { output in
      guard let digest,
        try fileDigest(descriptor: output.fileDescriptor, accepting: { $0.st_size == item.size })
          == digest
      else { throw CopyNode.changed }
      if let stamp = item.stamp {
        guard try CopyStamp(at: file.lastPathComponent, in: access.descriptor) == stamp else {
          throw CopyNode.changed
        }
      }
      try access.validate()
    }
  }
}

extension StoredOriginals {
  package func exportFolder(
    _ selection: Selection, to destination: URL, in parent: LocalCopyFolder,
    control: DownloadControl, progress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    guard selection.scan == scan, selection.count > 0 else { throw CopyNode.changed }
    try await OriginalFolderTransfer.save(
      for: profile, to: destination, in: parent, control: control, progress: progress
    ) {
      let access = try StoredOriginalAccess(folder, expected: identity)
      try await access.requireDetached()
      try parent.requireParent(of: destination)
      try parent.requireOutside(folder.deletingLastPathComponent())
      let plan = try originalPlan(selection, destination: destination)
      return OriginalFolderTransfer(
        archive: access.archive, plan: plan,
        check: {
          try parent.requireParent(of: destination)
          try access.validate()
        },
        review: { try await access.requireDetached() },
        expected: { index, path in
          guard index < selection.count else { throw CopyNode.changed }
          let record = files[selection.position(index)]
          guard path.utf8.elementsEqual(record.path.utf8), let i = record.index else {
            throw CopyNode.changed
          }
          return stamps[Int(i)]
        })
    }
  }

  private func originalPlan(_ selection: Selection, destination: URL) throws -> FolderSnapshot {
    var builder = try OriginalPlanBuilder(destination)
    var nonempty = 0
    for rank in 0..<selection.count {
      try Task.checkCancellation()
      let record = files[selection.position(rank)]
      let size = record.index.map { stamps[Int($0)].modified.bytes } ?? 0
      guard let leaf = record.path.remoteName else { throw CopyNode.changed }
      if size > 0 { nonempty += 1 }
      // All ancestors were checked against the sealed directory list in
      // this scan. Only parents of selected files can enter the result.
      try builder.include(record.path, Entry(name: leaf, size: size)) { path in
        guard let i = parents.firstIndex(of: path), parents[i].utf8.elementsEqual(path.utf8)
        else { throw FolderCopy.conflict(path) }
      }
    }
    // Bind restart to this disk and the sealed initial index, independently
    // of the in-memory filter and of device numbers after a restart.
    let source =
      "Mountly ejected originals 1/" + profile.uuidString + "/" + target + "/" + lowerHex(seal)
    let plan = try builder.finish(source: source, count: nonempty, bytes: selection.bytes)
    guard plan.files.count == selection.count else { throw CopyNode.changed }
    return plan
  }
}

extension StoredOriginals {
  package struct Audit: Sendable {
    package let verified: Selection
    package let unconfirmed: Selection
  }

  /// Each result points into the original snapshot, including after a
  /// filtered search. A later export must verify the files again.
  package func audit(
    _ selection: Selection,
    progress: @escaping @Sendable (EditSession.OfflineAudit) -> Void = { _ in }
  ) async throws -> Audit {
    guard selection.scan == scan, selection.count > 0 else { throw CopyNode.changed }
    return try await RecoveryIO.transfer(for: profile) {
      let access = try StoredOriginalAccess(folder, expected: identity)
      try await access.requireDetached()
      let result = try classify(selection, from: access, progress: progress)
      try await access.requireDetached()
      try Task.checkCancellation()
      return result
    }
  }

  private func classify(
    _ selection: Selection, from access: StoredOriginalAccess,
    progress: (EditSession.OfflineAudit) -> Void
  ) throws -> Audit {
    var valid = [UInt32]()
    var failed = [UInt32]()
    var read: Int64 = 0
    var confirmed: Int64 = 0
    for rank in 0..<selection.count {
      try Task.checkCancellation()
      let index = selection.position(rank)
      let value = item(files[index])
      do {
        try autoreleasepool {
          _ = try verifiedRead(value, from: access) { block in
            read += Int64(block.count)
            progress(.init(files: rank, bytes: read))
          }
        }
        valid.append(UInt32(index))
        confirmed += value.size
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // A broken disk lease invalidates the entire report. Only problems
        // with an individual original belong in the unconfirmed list.
        try access.validate()
        failed.append(UInt32(index))
      }
      progress(.init(files: rank + 1, bytes: read))
    }
    func subset(_ positions: [UInt32], bytes: Int64) -> Selection {
      if positions.count == selection.count { return selection }
      return Selection(
        filter: selection.filter, count: positions.count, bytes: bytes,
        scan: scan, positions: positions)
    }
    return Audit(
      verified: subset(valid, bytes: confirmed),
      unconfirmed: subset(failed, bytes: selection.bytes - confirmed))
  }
}
