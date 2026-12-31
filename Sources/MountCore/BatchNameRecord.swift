import Foundation

/// A snapshot of the observed result. This type cannot run a mutation.
/// Even a complete receipt only describes the instant of verification.
package struct BatchNameRecord: Sendable {
  static let manifest = "rename.plist"
  static let steps = "steps"
  static let completion = "finish.plist"
  struct Finish: Codable, Sendable {
    let id: UUID
    let count: Int
  }
  struct Header: Codable, Sendable {
    let format: BatchNameOperation
    let id, profile: UUID
    let target: String
    let started: Date
    let folder: String
    let pairs: [BatchNameFolder.Pair]
    let digests: [Data]
    let witness: ClaimWitness.Identity
    let ledger: CopyNode
    var prefix: String {
      let kind = format == .renameDAV ? "rename" : "s3-copy"
      return "\(kind)/\(id.uuidString)/\(target)/"
    }

    func validate(for profile: Profile, at url: URL, lock: ClaimWitness) throws {
      let observed = lock.identity
      guard format == BatchNameOperation(profile.kind), id.uuidString == url.lastPathComponent,
        self.profile == profile.id, target == profile.recoveryTarget(folder),
        witness.volume == observed.volume, witness.inode == observed.inode,
        witness.seconds == observed.seconds, witness.nanos == observed.nanos,
        started.timeIntervalSince1970.isFinite,
        (1...BatchNameFolder.limit).contains(pairs.count), digests.count == pairs.count,
        digests.allSatisfy({ $0.count == 32 })
      else { throw BatchReceipts.damaged }
      try BatchNameFolder.requirePath(folder)
      var names = Set<String>()
      for pair in pairs {
        guard BatchNameFolder.eligible(pair.from), BatchNameFolder.allowed(pair.to),
          names.insert(BatchNameFolder.key(pair.from.name)).inserted,
          names.insert(BatchNameFolder.key(pair.to)).inserted
        else { throw BatchReceipts.damaged }
        if format == .duplicateS3, !BatchNameFolder.canDuplicate(pair.from) {
          throw BatchReceipts.damaged
        }
        try BatchNameFolder.checkKey(pair.source(in: folder), profile: profile)
        try BatchNameFolder.checkKey(pair.destination(in: folder), profile: profile)
      }
    }
  }

  package enum Outcome: Sendable { case confirmed, uncertain, unattempted }
  package var pairs: [BatchNameFolder.Pair] { header.pairs }
  package var directory: String { header.folder }
  package var started: Date { header.started }
  package var confirmed: Int { receipts / 2 }
  package var uncertain: Int? { receipts.isMultiple(of: 2) ? nil : confirmed }
  package var complete: Bool { confirmed == pairs.count }
  package let url: URL
  let header: Header
  let receipts: Int
  let node: CopyNode
  package func outcome(_ index: Int) -> Outcome {
    if index == uncertain { return .uncertain }
    return index >= 0 && index < confirmed ? .confirmed : .unattempted
  }

  @concurrent package static func load(
    _ summary: BatchReceipts.Summary, profile: Profile, base: URL
  ) async throws -> Self {
    try await RecoveryIO.read(for: profile.id) {
      let url = base.appendingPathComponent(profile.id.uuidString, isDirectory: true)
        .appendingPathComponent(summary.id.lastPathComponent, isDirectory: true)
      guard summary.recognized else { throw BatchReceipts.damaged }
      try Journal.checkDirectory(url)
      let directory = try JournalFiles.Directory(url)
      guard directory.node == summary.node else { throw BatchReceipts.damaged }
      let lock = try ClaimWitness(folder: url, create: false)
      defer { lock.finishReview() }
      let header = try BatchReceipts.read(Header.self, manifest, in: url, maximum: 8 << 20)
      try header.validate(for: profile, at: url, lock: lock)
      let receipts = try BatchReceipts.acknowledged(
        in: url, file: steps, limit: header.pairs.count * 2,
        node: header.ledger, prefix: header.prefix)
      // A stopped process may not have a final count. If present, it
      // must agree even when damage erased a whole number of records.
      if try FolderCopy.info(url.appendingPathComponent(completion)) != nil {
        let finish = try BatchReceipts.read(Finish.self, completion, in: url, maximum: 4096)
        guard finish.id == header.id, finish.count == receipts,
          try JournalFiles.File(at: url.appendingPathComponent(steps).path).stamp.bytes
            == Int64(receipts * 32)
        else { throw BatchReceipts.damaged }
      }
      try directory.check()
      try Task.checkCancellation()
      return Self(url: url, header: header, receipts: receipts, node: directory.node)
    }
  }

  /// Only the unresolved operation can have a retained original.
  /// ExportFile validates the digest before its exclusive publication.
  @concurrent package func saveOriginal(to destination: URL, in parent: LocalCopyFolder)
    async throws
  {
    guard header.format == .renameDAV, let i = uncertain else { throw BatchReceipts.damaged }
    try await RecoveryIO.perform(for: header.profile) {
      try Journal.checkDirectory(url)
      guard try JournalFiles.Directory(url).node == node else { throw BatchReceipts.damaged }
      let lock = try ClaimWitness(folder: url, create: false)
      defer { lock.finishReview() }
      let archive = url.appendingPathComponent(String(i), isDirectory: true)
      let directory = try JournalFiles.Directory(archive)
      let file = archive.appendingPathComponent("upload.data")
      let observed = try JournalFiles.File(at: file.path)
      let container = url.standardizedFileURL.resolvingSymlinksInPath().path
      let output = destination.deletingLastPathComponent().standardizedFileURL
        .resolvingSymlinksInPath().path
      guard container != output, output.relativeLocalPath(to: container + "/") == nil,
        observed.stamp.bytes == pairs[i].from.size
      else { throw BatchReceipts.damaged }
      let export = try ExportFile(destination, in: parent)
      try export.copy(from: file, digest: header.digests[i]) {
        try directory.check()
        guard try JournalFiles.Directory(url).node == node,
          try JournalFiles.File(at: file.path) == observed
        else { throw BatchReceipts.damaged }
      }
    }
  }

  package enum Observation: Sendable { case original, renamed, duplicated, inconclusive }

  /// A follow-up is an observation, never a new approval or a retry.
  @concurrent package func observe(on storage: Storage) async throws -> Observation {
    guard let index = uncertain, BatchNameOperation(storage.profile.kind) == header.format,
      storage.profile.id == header.profile,
      storage.profile.recoveryTarget(directory) == header.target
    else {
      throw BatchNameFolder.changed
    }
    let session = storage.currentSession
    let pair = pairs[index]
    let channel = try await storage.batchNameTransport(session)
    let entries = try await channel.listing(directory)
    if header.format == .duplicateS3 {
      return try await observeDuplicate(
        pair, entries: entries, expected: header.digests[index], on: channel)
    }
    guard let entry = Self.singleEntry(pair, entries),
      entry.versioned, !entry.directory, entry.size == pair.from.size
    else { return .inconclusive }
    let path = directory.appendingRemote(entry.name)
    let digest = try await channel.digest(path, entry: entry)
    let after = try await channel.listing(directory)
    guard Self.singleEntry(pair, after) == entry, digest == header.digests[index] else {
      return .inconclusive
    }
    return entry.name.utf8.elementsEqual(pair.to.utf8) ? .renamed : .original
  }

  /// Accept exactly one of the two spellings, without case/width aliases
  /// or duplicate names. A newly created source keeps the result uncertain.
  static func singleEntry(_ pair: BatchNameFolder.Pair, _ entries: [Entry]) -> Entry? {
    let source = BatchNameFolder.key(pair.from.name)
    let target = BatchNameFolder.key(pair.to)
    var match: Entry?
    for entry in entries {
      let key = BatchNameFolder.key(entry.name)
      guard key == source || key == target else { continue }
      guard match == nil,
        entry.name.utf8.elementsEqual(pair.from.name.utf8)
          || entry.name.utf8.elementsEqual(pair.to.utf8)
      else { return nil }
      match = entry
    }
    return match
  }
}
